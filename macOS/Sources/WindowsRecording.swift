import Foundation

struct WindowsBlockTimeline {
    let blocks: [Recording.WindowsBlock]
    private let offsetTicks: Int64
    private let origin: Int64
    private let ticksPerSecond = Double(Recording.ticksPerSecond)

    init(_ blocks: [Recording.WindowsBlock], offsetTicks: Int64) throws {
        guard let origin = blocks.first?.ticks else { throw RecordingError.empty }
        self.blocks = blocks
        self.offsetTicks = offsetTicks
        self.origin = origin
    }

    func relativeTime(_ time: Double) -> Double {
        guard offsetTicks != 0 else { return time }
        let nearestTick = (time * ticksPerSecond).rounded()
        // A timeline label at a sample may differ from its tick grid by one floating-point step.
        if abs(nearestTick / ticksPerSecond - time) <= time.ulp {
            return (nearestTick - Double(offsetTicks)) / ticksPerSecond
        }
        return time - Double(offsetTicks) / ticksPerSecond
    }

    func startTime(_ index: Int) -> Double { Double(blocks[index].ticks - origin) / ticksPerSecond }

    func blockIndex(at time: Double, upperBound: Int) -> Int {
        var lower = 0
        var upper = upperBound
        while upper - lower > 1 {
            let middle = lower + (upper - lower) / 2
            if startTime(middle) > time { upper = middle }
            else { lower = middle }
        }
        return lower
    }
}

extension Recording {
    struct WindowsWallClockFormatter {
        private let formatter: DateFormatter
        private var lastSecond: Int64?
        private var date = ""

        init(dateFormat: String = "yyyy-MM-dd'T'HH:mm:ss") {
            formatter = Recording.windowsClockDateFormatter(dateFormat: dateFormat)
        }

        mutating func string(from ticks: Int64) -> String {
            let seconds = ticks / Recording.ticksPerSecond
            if seconds != lastSecond {
                let unixSeconds = seconds - Recording.unixEpochTicks / Recording.ticksPerSecond
                date = formatter.string(from: Date(timeIntervalSince1970: Double(unixSeconds)))
                lastSecond = seconds
            }
            let fraction = String(format: "%07lld", ticks % Recording.ticksPerSecond)
            return "\(date).\(fraction)"
        }
    }

    static func wallClockTicks(_ date: Date) -> Int64 {
        let localSeconds = date.timeIntervalSince1970 + Double(TimeZone.current.secondsFromGMT(for: date))
        return unixEpochTicks + Int64((localSeconds * Double(ticksPerSecond)).rounded())
    }

    func writeIOTPL(to destination: URL) throws {
        let origin = try validateWindowsExport()
        let blockCount: Int
        let rawPointCount: Int
        if let windowsBlocks {
            blockCount = windowsBlocks.count
            rawPointCount = windowsBlocks.reduce(0) { $0 + $1.rawPointCount }
        } else {
            var count = 0
            var rangeStart = 0
            while rangeStart < readings.count {
                rangeStart = blockEnd(startingAt: rangeStart)
                count += 1
            }
            blockCount = count
            rawPointCount = readings.count
        }
        let payloadSize = MemoryLayout<UInt32>.size + blockCount * Self.windowsBlockHeaderBytes
            + rawPointCount * Self.windowsRawPointBytes
        guard payloadSize <= Self.maxWindowsPayloadSize else {
            throw RecordingError.tooLarge
        }
        try writeAtomically(to: destination) { file in
            var context: OpaquePointer?
            let created = LZ4F_createCompressionContext(&context, UInt32(LZ4F_VERSION))
            guard LZ4F_isError(created) == 0, let context else { throw RecordingError.invalid }
            defer { LZ4F_freeCompressionContext(context) }

            let chunkSize = 64 * 1024
            let capacity = chunkSize + Self.blockSize * Self.windowsRawPointBytes + Self.windowsBlockHeaderBytes
            var destination = Data(count: LZ4F_compressBound(capacity, nil))
            func emit(_ compress: (UnsafeMutableRawBufferPointer) -> Int) throws {
                let written = destination.withUnsafeMutableBytes(compress)
                guard LZ4F_isError(written) == 0 else { throw RecordingError.invalid }
                if written > 0 { try file.write(contentsOf: destination.prefix(written)) }
            }
            try emit { LZ4F_compressBegin(context, $0.baseAddress, $0.count, nil) }

            var payload = Data()
            payload.appendLE(UInt32(blockCount))
            func flush() throws {
                try emit { output in
                    payload.withUnsafeBytes { input in
                        LZ4F_compressUpdate(context, output.baseAddress, output.count, input.baseAddress, input.count, nil)
                    }
                }
                payload.removeAll(keepingCapacity: true)
            }
            try forEachExportBlock(origin: origin) { block, ticks, voltage, current in
                payload.appendLE(ticks)
                payload.appendLE(voltage.bitPattern)
                payload.appendLE(current.bitPattern)
                payload.appendLE(UInt32(block.count))
                for reading in block {
                    payload.appendLE(reading.voltage.bitPattern)
                    if payload.count >= chunkSize { try flush() }
                }
                payload.appendLE(UInt32(block.count))
                for reading in block {
                    payload.appendLE(reading.current.bitPattern)
                    if payload.count >= chunkSize { try flush() }
                }
                if payload.count >= chunkSize { try flush() }
            }
            if !payload.isEmpty { try flush() }
            try emit { LZ4F_compressEnd(context, $0.baseAddress, $0.count, nil) }
        }
    }

    func writeWindowsCSV(to destination: URL) throws {
        let origin = try validateWindowsExport()
        var formatter = WindowsWallClockFormatter()
        try writeAtomically(to: destination) { file in
            try file.write(contentsOf: Data("time,Voltage(V),Current(mA),raw voltage data(V),raw current data(mA)\r\n".utf8))
            var buffer = ""
            try forEachExportBlock(origin: origin) { block, ticks, voltage, current in
                let timestamp = formatter.string(from: ticks)
                let voltages = block.map { String($0.voltage) }.joined(separator: ";")
                let currents = block.map { String($0.current) }.joined(separator: ";")
                buffer += "\(timestamp),\(voltage),\(current),\(voltages),\(currents)\r\n"
                if buffer.utf8.count >= 64 * 1024 {
                    try file.write(contentsOf: Data(buffer.utf8))
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            try file.write(contentsOf: Data(buffer.utf8))
        }
    }

    static func windowsClockDateFormatter(dateFormat: String = "yyyy-MM-dd'T'HH:mm:ss") -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = dateFormat
        // DateTime uses Gregorian dates from year 1, including dates before the usual cutover.
        formatter.gregorianStartDate = Date(timeIntervalSince1970: -Double(unixEpochTicks / ticksPerSecond))
        formatter.isLenient = false
        return formatter
    }

    private func blockEnd(startingAt start: Int) -> Int {
        if detail == .blockValues { return start + 1 }
        let first = readings[start].time
        let limit = min(start + Self.blockSize, readings.count)
        var end = start + 1
        while end < limit {
            let delta = (readings[end].time - first) * Double(Self.ticksPerSecond)
            guard abs(delta - Double(end - start) * Double(Self.sampleTicks)) < 0.5 else { break }
            end += 1
        }
        return end
    }

    private func forEachExportBlock(
        origin: Int64, _ body: (ArraySlice<Reading>, Int64, Double, Double) throws -> Void
    ) throws {
        if let windowsBlocks {
            for block in windowsBlocks {
                let start = block.firstReadingIndex
                // Scalar-only blocks have a display reading and an empty raw array.
                try body(readings[start..<(start + block.rawPointCount)], block.ticks, block.voltage, block.current)
            }
            return
        }
        var start = 0
        while start < readings.count {
            let end = blockEnd(startingAt: start)
            let block = readings[start..<end]
            let time = origin + Int64((readings[start].time * Double(Self.ticksPerSecond)).rounded())
            let count = Double(block.count)
            let voltage = block.reduce(0.0) { $0 + $1.voltage / count }
            let current = block.reduce(0.0) { $0 + $1.current / count }
            try body(block, time, voltage, current)
            start = end
        }
    }

    var supportsWindowsSelection: Bool {
        if let windowsBlocks { return windowsBlocks.count >= 2 }
        guard readings.count >= 2, readings.count <= Self.maxReadings else { return false }
        return blockEnd(startingAt: 0) < readings.count
    }

    func windowsBlockTimeline() throws -> WindowsBlockTimeline {
        if let windowsBlocks { return try WindowsBlockTimeline(windowsBlocks, offsetTicks: 0) }
        _ = try validateWindowsExport()

        var blocks: [WindowsBlock] = []
        // Analysis uses the same ticks and means as an export, relative to the source timeline.
        try forEachExportBlock(origin: 0) { samples, ticks, voltage, current in
            try Task.checkCancellation()
            blocks.append(WindowsBlock(ticks: ticks, voltage: voltage, current: current,
                                       firstReadingIndex: samples.startIndex, rawPointCount: samples.count))
        }
        return try WindowsBlockTimeline(blocks, offsetTicks: blocks.first?.ticks ?? 0)
    }

    private func validateWindowsExport() throws -> Int64 {
        guard !readings.isEmpty else { throw RecordingError.empty }
        guard readings.count <= Self.maxReadings else { throw RecordingError.tooLarge }
        let origin = startTicks ?? Self.wallClockTicks(Date())
        guard (0...Self.maxTicks).contains(origin) else { throw RecordingError.invalid }
        if let windowsBlocks {
            for (index, block) in windowsBlocks.enumerated() {
                let next = index + 1 < windowsBlocks.count ? windowsBlocks[index + 1].ticks : nil
                let lastOffset = block.sampleTickOffset(at: max(0, block.rawPointCount - 1), overlapSpan: block.overlapSpan(before: next))
                guard block.ticks <= Self.maxTicks - lastOffset else { throw RecordingError.invalid }
            }
            return origin
        }
        var last = -Double.infinity
        for reading in readings {
            let offset = (reading.time * Double(Self.ticksPerSecond)).rounded()
            guard reading.time >= last, offset >= -Double(Self.maxTicks), offset <= Double(Self.maxTicks),
                  reading.voltage.isFinite, reading.current.isFinite, reading.power.isFinite,
                  (0...Self.maxTicks).contains(origin + Int64(offset)) else { throw RecordingError.invalid }
            last = reading.time
        }
        return origin
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

extension Recording {
    func writeWindowsExecutable(template: URL, to destination: URL) throws {
        let original = template.resolvingSymlinksInPath()
        let resolvedDestination = destination.resolvingSymlinksInPath()
        guard original != resolvedDestination else { throw RecordingError.overwritingTemplate }
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        if let templateID = try original.resourceValues(forKeys: key).fileResourceIdentifier,
           let destinationID = try? resolvedDestination.resourceValues(forKeys: key).fileResourceIdentifier,
           templateID.isEqual(destinationID) {
            throw RecordingError.overwritingTemplate
        }
        let input = try FileHandle(forReadingFrom: original)
        defer { try? input.close() }
        let stockSize = try input.seekToEnd()
        try input.seek(toOffset: 0)
        guard let header = try input.read(upToCount: 64), header.count == 64,
              header.prefix(2) == Data("MZ".utf8) else { throw RecordingError.invalidTemplate }
        let peOffset = header.withUnsafeBytes { UInt64($0.loadUnaligned(fromByteOffset: 60, as: UInt32.self).littleEndian) }
        guard peOffset >= 64, peOffset + 4 <= stockSize else { throw RecordingError.invalidTemplate }
        try input.seek(toOffset: peOffset)
        guard try input.read(upToCount: 4) == Data([0x50, 0x45, 0, 0]) else { throw RecordingError.invalidTemplate }

        let marker = Data("iotpower_samples_contain_here".utf8)
        let trailerSize = UInt64(marker.count + 8)
        var templateSize = stockSize
        if stockSize > trailerSize {
            try input.seek(toOffset: stockSize - trailerSize)
            if let trailer = try input.read(upToCount: Int(trailerSize)), trailer.suffix(marker.count) == marker {
                let attachedSize = trailer.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
                guard attachedSize > 0, attachedSize <= stockSize - trailerSize,
                      stockSize - trailerSize - attachedSize > peOffset + 4 else { throw RecordingError.invalidTemplate }
                templateSize -= attachedSize + trailerSize
            }
        }

        let packed = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: packed) }
        try writeIOTPL(to: packed)
        let attachment = try FileHandle(forReadingFrom: packed)
        defer { try? attachment.close() }
        let sampleSize = try attachment.seekToEnd()
        let sizeLimit = UInt64(Self.maxWindowsContainerSize)
        guard templateSize <= sizeLimit, sampleSize + trailerSize <= sizeLimit - templateSize
        else { throw RecordingError.tooLarge }

        try input.seek(toOffset: 0)
        try attachment.seek(toOffset: 0)
        try writeAtomically(to: destination) { output in
            func copy(_ file: FileHandle, size: UInt64) throws {
                var remaining = size
                while remaining > 0 {
                    guard let data = try file.read(upToCount: Int(min(remaining, 64 * 1024))), !data.isEmpty else {
                        throw RecordingError.invalid
                    }
                    try output.write(contentsOf: data)
                    remaining -= UInt64(data.count)
                }
            }
            try copy(input, size: templateSize)
            try copy(attachment, size: sampleSize)
            var footer = Data()
            footer.appendLE(sampleSize)
            footer.append(marker)
            try output.write(contentsOf: footer)
        }
    }
}
