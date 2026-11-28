import Foundation

struct Reading {
    let time: Double
    let voltage: Double
    let current: Double
    var power: Double { voltage * current }
    var isValid: Bool { time.isFinite && time >= 0 && voltage.isFinite && current.isFinite && power.isFinite }
}

enum RecordingDetail: UInt8 {
    case raw, blockValues, unverified

    var label: String {
        switch self {
        case .raw: return tr("含原始采样点")
        case .blockValues: return tr("仅有块值 · 无原始点")
        case .unverified: return tr("原始采样率未知")
        }
    }

    var interval: Double? {
        switch self {
        case .raw: return Recording.sampleInterval
        case .blockValues: return Recording.blockInterval
        case .unverified: return nil
        }
    }

    fileprivate var pointCSVDetailColumn: String {
        switch self {
        case .raw: return ",raw_sample"
        case .blockValues: return ",block_value"
        case .unverified: return ""
        }
    }
}

struct Recording {
    struct WindowsBlock {
        let ticks: Int64
        let voltage: Double
        let current: Double
        let firstReadingIndex: Int
        let rawPointCount: Int

        func mean(relativeTo origin: Int64) -> Reading {
            Reading(time: Double(ticks - origin) / Double(Recording.ticksPerSecond), voltage: voltage, current: current)
        }

        func overlapSpan(before nextTicks: Int64?) -> Int64? {
            guard rawPointCount > 1, let nextTicks, nextTicks >= ticks else { return nil }
            let span = nextTicks - ticks
            return span <= Int64(rawPointCount - 1) * Recording.sampleTicks ? span : nil
        }

        func sampleTickOffset(at index: Int, overlapSpan: Int64? = nil) -> Int64 {
            guard let overlapSpan else { return Int64(index) * Recording.sampleTicks }
            // An overlapping span is bounded by the nominal interval and the maximum sample count.
            return overlapSpan * Int64(index) / Int64(rawPointCount)
        }
    }

    struct Instrument: Equatable {
        let model: OutputModel
        let firmwareVersion: String?

        var label: String { tr("仪表 \(model.rawValue) · 固件 \(firmwareVersion ?? tr("未读到"))") }
    }

    let name: String
    var readings: [Reading] {
        didSet { windowsBlocks = nil }
    }
    var startTicks: Int64? = nil {
        didSet { if startTicks != oldValue { windowsBlocks = nil } }
    }
    var detail: RecordingDetail = .raw {
        didSet { if detail != oldValue { windowsBlocks = nil } }
    }
    private(set) var windowsBlocks: [WindowsBlock]? = nil
    var instrument: Instrument? = nil

    static let sampleInterval = 0.0001
    static let sampleTicks: Int64 = 1_000
    static let blockSize = 80
    static let blockInterval = Double(blockSize) * sampleInterval
    static let maxReadings = 10_000_000
    static let maxFileSize = 256 * 1024 * 1024
    static let windowsBlockHeaderBytes = 32
    static let windowsRawPointBytes = 16
    // One raw point per block uses the most space for a given number of readings.
    static let maxWindowsBlockBytes = maxReadings * (windowsBlockHeaderBytes + windowsRawPointBytes)
    static let maxWindowsPayloadSize = MemoryLayout<UInt32>.size + maxWindowsBlockBytes
    static let maxWindowsContainerSize = 512 * 1024 * 1024
    // Ten million Windows CSV rows can use up to 129 bytes each for timestamps, values and delimiters.
    static let maxCSVFileSize = 1280 * 1024 * 1024
    static let ticksPerSecond: Int64 = 10_000_000
    static let unixEpochTicks: Int64 = 621_355_968_000_000_000
    static let maxTicks: Int64 = 3_155_378_975_999_999_999
    static let filenameExtensions = ["iotpl", "iotps", CaptureJournal.fileExtension, "csv", "exe"]
    private static let pointCSVHeader = "time_s,voltage_v,current_ma,power_mw"

    static func canOpen(_ url: URL) -> Bool {
        url.isFileURL && filenameExtensions.contains(url.pathExtension.lowercased())
    }

    func recordedWallClock(at index: Int) -> String? {
        guard readings.indices.contains(index) else { return nil }
        let ticks: Int64
        if let windowsBlocks, !windowsBlocks.isEmpty {
            var lower = 0
            var upper = windowsBlocks.count
            while upper - lower > 1 {
                let middle = lower + (upper - lower) / 2
                if windowsBlocks[middle].firstReadingIndex <= index { lower = middle }
                else { upper = middle }
            }
            let block = windowsBlocks[lower]
            let next = lower + 1 < windowsBlocks.count ? windowsBlocks[lower + 1].ticks : nil
            ticks = block.ticks + block.sampleTickOffset(at: index - block.firstReadingIndex,
                                                        overlapSpan: block.overlapSpan(before: next))
        } else {
            guard let startTicks, (0...Self.maxTicks).contains(startTicks),
                  let shifted = try? CaptureJournal.shiftedTicks(startTicks, by: readings[index].time) else { return nil }
            ticks = shifted
        }
        guard (0...Self.maxTicks).contains(ticks) else { return nil }
        var formatter = WindowsWallClockFormatter(dateFormat: "yyyy-MM-dd HH:mm:ss")
        return formatter.string(from: ticks)
    }

    static func load(_ url: URL) throws -> Recording {
        guard canOpen(url) else { throw RecordingError.unsupported }
        let fileExtension = url.pathExtension.lowercased()
        let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let sizeLimit: Int
        switch fileExtension {
        case "csv": sizeLimit = maxCSVFileSize
        case "iotps": sizeLimit = maxWindowsBlockBytes
        case "iotpl", "exe": sizeLimit = maxWindowsContainerSize
        default: sizeLimit = maxFileSize
        }
        guard fileSize <= sizeLimit else { throw RecordingError.tooLarge }
        var (readings, startTicks, detail): ([Reading], Int64?, RecordingDetail)
        var windowsBlocks: [WindowsBlock]? = nil
        var instrument: Instrument? = nil
        switch fileExtension {
        case "csv":
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            (readings, startTicks, detail, windowsBlocks) = try parseCSV(file)
        case CaptureJournal.fileExtension:
            let source = try Data(contentsOf: url, options: .mappedIfSafe)
            let recovering = url.deletingPathExtension().pathExtension == "partial"
            (readings, startTicks, detail, instrument) = try CaptureJournal.decode(source, recovering: recovering)
        case "iotpl", "exe":
            let source = try Data(contentsOf: url, options: .mappedIfSafe)
            let frame = try fileExtension == "exe" ? embeddedFrame(source) : source
            (readings, startTicks, detail, windowsBlocks) = try parseBinary(decompress(frame), hasBlockCount: true)
        case "iotps":
            let source = try Data(contentsOf: url, options: .mappedIfSafe)
            (readings, startTicks, detail, windowsBlocks) = try parseBinary(source, hasBlockCount: false)
        default:
            throw RecordingError.unsupported
        }
        guard !readings.isEmpty else { throw RecordingError.empty }
        if let windowsBlocks, let startTicks {
            spaceOverlappingBlocks(&readings, blocks: windowsBlocks, origin: startTicks)
        }
        if zip(readings, readings.dropFirst()).contains(where: { $0.time > $1.time }) {
            windowsBlocks = nil
            readings.sort { $0.time < $1.time }
            let origin = readings[0].time
            if let ticks = startTicks {
                startTicks = ticks + Int64((origin * Double(ticksPerSecond)).rounded())
            }
            readings = readings.map { Reading(time: $0.time - origin, voltage: $0.voltage, current: $0.current) }
        }
        return Recording(name: url.deletingPathExtension().lastPathComponent, readings: readings,
                         startTicks: startTicks, detail: detail, windowsBlocks: windowsBlocks, instrument: instrument)
    }

    private static func spaceOverlappingBlocks(_ readings: inout [Reading], blocks: [WindowsBlock], origin: Int64) {
        let pairs = zip(blocks, blocks.dropFirst())
        guard pairs.allSatisfy({ $0.ticks <= $1.ticks }) else { return }
        for (block, next) in pairs {
            guard let span = block.overlapSpan(before: next.ticks) else { continue }
            // Keep block order while fitting samples before the next block starts, as on the Windows timeline.
            for offset in 1..<block.rawPointCount {
                let index = block.firstReadingIndex + offset
                let raw = readings[index]
                let ticks = block.ticks - origin + block.sampleTickOffset(at: offset, overlapSpan: span)
                readings[index] = Reading(time: Double(ticks) / Double(ticksPerSecond), voltage: raw.voltage, current: raw.current)
            }
        }
    }

    private static func embeddedFrame(_ data: Data) throws -> Data {
        let marker = Data("iotpower_samples_contain_here".utf8)
        let footerSize = marker.count + 8
        guard data.count > footerSize, data.suffix(marker.count) == marker else {
            throw RecordingError.noEmbeddedRecording
        }
        let footer = data.count - footerSize
        let length = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: footer, as: UInt64.self).littleEndian }
        guard length > 0, length <= footer else { throw RecordingError.invalid }
        return data.subdata(in: (footer - Int(length))..<footer)
    }

    static func decompress(_ input: Data, limit: Int = maxWindowsPayloadSize) throws -> Data {
        var context: OpaquePointer?
        guard LZ4F_isError(LZ4F_createDecompressionContext(&context, UInt32(LZ4F_VERSION))) == 0,
              let context else { throw RecordingError.invalid }
        defer { LZ4F_freeDecompressionContext(context) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        try input.withUnsafeBytes { encoded in
            guard let start = encoded.baseAddress else { throw RecordingError.invalid }
            var offset = 0
            while true {
                var consumed = encoded.count - offset
                var produced = buffer.count
                let next = buffer.withUnsafeMutableBytes { decoded in
                    LZ4F_decompress(context, decoded.baseAddress, &produced, start + offset, &consumed, nil)
                }
                guard LZ4F_isError(next) == 0 else { throw RecordingError.invalid }
                guard output.count + produced <= limit else { throw RecordingError.tooLarge }
                output.append(contentsOf: buffer.prefix(produced))
                offset += consumed
                if next == 0 {
                    guard offset == encoded.count else { throw RecordingError.invalid }
                    break
                }
                guard consumed > 0 || produced > 0 else { throw RecordingError.invalid }
            }
        }
        return output
    }

    private static func parseBinary(_ data: Data, hasBlockCount: Bool) throws -> ([Reading], Int64?, RecordingDetail, [WindowsBlock]?) {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            func read<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
                guard bytes.count - offset >= MemoryLayout<T>.size else { throw RecordingError.invalid }
                let value = bytes.loadUnaligned(fromByteOffset: offset, as: T.self).littleEndian
                offset += MemoryLayout<T>.size
                return value
            }
            func readValues() throws -> [Double] {
                let length = Int(try read(UInt32.self))
                guard length <= (bytes.count - offset) / 8, length <= maxReadings else { throw RecordingError.invalid }
                return try (0..<length).map { _ in Double(bitPattern: try read(UInt64.self)) }
            }

            // Uncompressed Windows disk recordings store the same blocks through EOF, without a count.
            let expectedBlocks = hasBlockCount ? Int(try read(UInt32.self)) : nil
            if let expectedBlocks, expectedBlocks > (bytes.count - offset) / windowsBlockHeaderBytes {
                throw RecordingError.invalid
            }
            var blockCount = 0
            var readings: [Reading] = []
            var start: Int64?
            var hasRawBlocks = false
            var hasScalarBlocks = false
            var originalBlocks: [WindowsBlock]? = []
            while offset < bytes.count {
                guard blockCount != expectedBlocks else { throw RecordingError.invalid }
                let ticks = try read(Int64.self)
                guard (0...maxTicks).contains(ticks) else { throw RecordingError.invalid }
                if start == nil { start = ticks }
                let voltage = Double(bitPattern: try read(UInt64.self))
                let current = Double(bitPattern: try read(UInt64.self))
                let voltages = try readValues()
                let currents = try readValues()
                hasRawBlocks = hasRawBlocks || voltages.count > 1
                hasScalarBlocks = hasScalarBlocks || voltages.count <= 1
                let block = WindowsBlock(ticks: ticks, voltage: voltage, current: current,
                                         firstReadingIndex: readings.count, rawPointCount: voltages.count)
                let mean = block.mean(relativeTo: start ?? ticks)
                if mean.isValid { originalBlocks?.append(block) } else { originalBlocks = nil }
                try appendBlock(&readings, time: mean.time, voltage: voltage, current: current,
                                voltages: voltages, currents: currents)
                blockCount += 1
            }
            guard expectedBlocks == nil || blockCount == expectedBlocks else { throw RecordingError.invalid }
            return (readings, start, windowsDetail(raw: hasRawBlocks, scalar: hasScalarBlocks), originalBlocks)
        }
    }

    private static func windowsDetail(raw: Bool, scalar: Bool) -> RecordingDetail {
        if raw { return scalar ? .unverified : .raw }
        return .blockValues
    }

    private static func parseCSV(_ file: FileHandle) throws -> ([Reading], Int64?, RecordingDetail, [WindowsBlock]?) {
        var lines = CSVLineReader(file: file)
        guard let header = try lines.next()?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
        else { throw RecordingError.empty }
        let columns = header.split(separator: ",").prefix(3)
        let relativeTime = columns.elementsEqual(["time_s", "voltage_v", "current_ma"])
        let declaredDetail = [RecordingDetail.raw, .blockValues].first {
            header == pointCSVHeader + $0.pointCSVDetailColumn
        }
        guard relativeTime || columns.elementsEqual(["time", "voltage(v)", "current(ma)"]) else {
            throw RecordingError.unsupported
        }

        var readings: [Reading] = []
        var start: Double?
        var absoluteStart: Int64?
        var hasRawBlocks = false
        var hasScalarBlocks = false
        var originalBlocks: [WindowsBlock]? = relativeTime ? nil : []
        let formatter = windowsClockDateFormatter()
        var lastPrefix = ""
        var lastSecond: Int64 = 0

        while let line = try lines.next() {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 3, relativeTime || fields.count <= 5,
                  let voltage = Double(fields[1]), let current = Double(fields[2]) else {
                throw RecordingError.invalid
            }
            if declaredDetail != nil, fields.count != 5 || fields[4] != "1" { throw RecordingError.invalid }
            let time: Double
            let blockTicks: Int64?
            if relativeTime {
                guard let seconds = Double(fields[0]), seconds.isFinite else { throw RecordingError.invalid }
                if start == nil { start = seconds }
                time = seconds - (start ?? seconds)
                blockTicks = nil
            } else {
                let prefix = String(fields[0].prefix(19))
                if prefix != lastPrefix {
                    guard let date = formatter.date(from: prefix) else { throw RecordingError.invalid }
                    lastSecond = unixEpochTicks + Int64(date.timeIntervalSince1970) * ticksPerSecond
                    lastPrefix = prefix
                }
                let suffix = fields[0].dropFirst(19)
                let digits = suffix.dropFirst()
                guard suffix.isEmpty || (suffix.first == "." && (1...7).contains(digits.count)
                    && digits.allSatisfy({ ("0"..."9").contains($0) })) else { throw RecordingError.invalid }
                let fraction = Int64(String(digits).padding(toLength: 7, withPad: "0", startingAt: 0)) ?? 0
                let ticks = lastSecond + fraction
                guard (0...maxTicks).contains(ticks) else { throw RecordingError.invalid }
                if absoluteStart == nil { absoluteStart = ticks }
                time = Double(ticks - (absoluteStart ?? ticks)) / Double(ticksPerSecond)
                blockTicks = ticks
            }
            func values(at index: Int) throws -> [Double] {
                guard !relativeTime, fields.indices.contains(index), !fields[index].isEmpty else { return [] }
                return try fields[index].split(separator: ";", omittingEmptySubsequences: false).map {
                    guard let number = Double($0) else { throw RecordingError.invalid }
                    return number
                }
            }

            let voltages = try values(at: 3)
            let currents = try values(at: 4)
            hasRawBlocks = hasRawBlocks || voltages.count > 1
            hasScalarBlocks = hasScalarBlocks || voltages.count <= 1
            if let blockTicks {
                let mean = Reading(time: time, voltage: voltage, current: current)
                if mean.isValid {
                    originalBlocks?.append(WindowsBlock(ticks: blockTicks, voltage: voltage, current: current,
                                                         firstReadingIndex: readings.count, rawPointCount: voltages.count))
                } else {
                    originalBlocks = nil
                }
            }
            try appendBlock(&readings, time: time, voltage: voltage, current: current,
                            voltages: voltages, currents: currents)
        }
        let detail: RecordingDetail = relativeTime
            ? (declaredDetail ?? .unverified)
            : windowsDetail(raw: hasRawBlocks, scalar: hasScalarBlocks)
        return (readings, absoluteStart, detail, originalBlocks)
    }

    private static func appendBlock(
        _ readings: inout [Reading], time: Double, voltage: Double, current: Double,
        voltages: [Double], currents: [Double]
    ) throws {
        guard voltages.count == currents.count else { throw RecordingError.invalid }
        guard readings.count + max(1, voltages.count) <= maxReadings else { throw RecordingError.tooLarge }
        guard time.isFinite else { throw RecordingError.invalid }
        if voltages.isEmpty {
            guard voltage.isFinite, current.isFinite, (voltage * current).isFinite else { throw RecordingError.invalid }
            readings.append(Reading(time: time, voltage: voltage, current: current))
            return
        }
        for index in voltages.indices {
            let v = voltages[index]
            let i = currents[index]
            guard v.isFinite, i.isFinite, (v * i).isFinite else { throw RecordingError.invalid }
            readings.append(Reading(time: time + Double(index) * sampleInterval, voltage: v, current: i))
        }
    }

    func writeAtomically(to destination: URL, _ write: (FileHandle) throws -> Void) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data().write(to: temporary, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: temporary)
        defer { try? file.close() }
        try write(file)
        try file.close()
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    func writeCSV(to destination: URL) throws {
        guard readings.count <= Self.maxReadings else { throw RecordingError.tooLarge }
        try writeAtomically(to: destination) { file in
            let detailColumn = detail.pointCSVDetailColumn
            let detailMarker = detailColumn.isEmpty ? "" : ",1"
            try file.write(contentsOf: Data("\(Self.pointCSVHeader)\(detailColumn)\n".utf8))
            var chunk = ""
            for reading in readings {
                chunk += "\(reading.time),\(reading.voltage),\(reading.current),\(reading.power)\(detailMarker)\n"
                if chunk.utf8.count >= 64 * 1024 {
                    try file.write(contentsOf: Data(chunk.utf8))
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            try file.write(contentsOf: Data(chunk.utf8))
        }
    }

    static func example() -> Recording {
        let readings = (0..<24_000).map { index -> Reading in
            let t = Double(index) * sampleInterval
            let phase = t.truncatingRemainder(dividingBy: 0.34)
            let burst = phase < 0.018 ? 63 * exp(-65 * phase) + 19 : (phase < 0.105 ? 13 : 0)
            let current = 0.7 + burst + 0.32 * sin(t * 1410) + 0.18 * sin(t * 9001)
            let voltage = 4.18 - current * 0.0012 + 0.002 * sin(t * 200)
            return Reading(time: t, voltage: voltage, current: current)
        }
        return Recording(name: tr("演示记录"), readings: readings)
    }
}

private struct CSVLineReader {
    // Decode complete lines in batches so memory is driven by the readings, not by the whole CSV text.
    private static let chunkSize = 256 * 1024
    private let file: FileHandle
    private var pending = Data()
    private var lines = [Substring]().makeIterator()
    private var bytesRead = 0
    private var finished = false

    init(file: FileHandle) {
        self.file = file
    }

    mutating func next() throws -> Substring? {
        while true {
            if let line = lines.next() { return line }
            if finished { return nil }
            try readBatch()
        }
    }

    private mutating func readBatch() throws {
        // Release Foundation's temporary data and string objects for each batch, including on worker queues.
        try autoreleasepool {
            let end: Int
            if let chunk = try file.read(upToCount: Self.chunkSize), !chunk.isEmpty {
                bytesRead += chunk.count
                guard bytesRead <= Recording.maxCSVFileSize else { throw RecordingError.tooLarge }
                let previousCount = pending.count
                pending.append(chunk)
                end = pending.withUnsafeBytes { bytes in
                    Self.lastLineEnd(in: bytes, startingAt: previousCount)
                }
                if end == 0 {
                    guard pending.count <= Recording.maxFileSize else { throw RecordingError.tooLarge }
                    return
                }
            } else {
                finished = true
                end = pending.count
            }
            guard let text = String(data: pending.prefix(end), encoding: .utf8) else { throw RecordingError.invalid }
            pending = Data(pending.dropFirst(end))
            lines = text.split(whereSeparator: \.isNewline).makeIterator()
        }
    }

    private static func lastLineEnd(in bytes: UnsafeRawBufferPointer, startingAt start: Int) -> Int {
        // Only a newly read byte can end a line that was incomplete in the previous read.
        for index in stride(from: bytes.count - 1, through: start, by: -1) {
            switch bytes[index] {
            case 0x0a...0x0d:
                return index + 1
            case 0x85 where index >= 1 && bytes[index - 1] == 0xc2:
                return index + 1
            case 0xa8, 0xa9:
                if index >= 2, bytes[index - 2] == 0xe2, bytes[index - 1] == 0x80 { return index + 1 }
            default:
                continue
            }
        }
        return 0
    }
}

enum RecordingError: LocalizedError {
    case unsupported, invalid, empty, tooLarge, noEmbeddedRecording, invalidTemplate, overwritingTemplate

    var errorDescription: String? {
        switch self {
        case .unsupported: return tr("请选择 .iotpl、.iotps、.iotlog、.csv 或含采样数据的 .exe。")
        case .invalid: return tr("记录格式无效或文件不完整。")
        case .empty: return tr("记录中没有采样数据。")
        case .tooLarge: return tr("采样点上限为 1,000 万。CSV 文件上限为 1.25 GiB，Windows 压缩记录和自执行 EXE 上限为 512 MiB，Mac 本地记录上限为 256 MiB。")
        case .noEmbeddedRecording: return tr("此 EXE 没有内嵌采样记录。")
        case .invalidTemplate: return tr("请选择有效的 Windows IOTPower.exe 作为模板。")
        case .overwritingTemplate: return tr("请选择不同的文件名，保留原始 Windows 程序模板。")
        }
    }
}
