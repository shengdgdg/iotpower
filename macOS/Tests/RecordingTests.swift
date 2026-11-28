import Foundation

struct RecordingTests {
    static func stressWindowsBlocks(_ root: URL) throws {
        let count = 10_000_000
        let origin: Int64 = 638_465_107_200_000_001
        let source = root.appendingPathComponent("dense.iotps")
        let output = root.appendingPathComponent("dense.iotpl")
        let shell = Recording(name: "Long Windows blocks", readings: [])
        try shell.writeAtomically(to: source) { file in
            var chunk = Data()
            for start in stride(from: 0, to: count, by: 4096) {
                for index in start..<min(start + 4096, count) {
                    let current = Double(index % 73) / 16
                    chunk.appendLE(origin + Int64(index) * 80_000)
                    chunk.appendLE(4.0.bitPattern)
                    chunk.appendLE((current + 0.125).bitPattern)
                    chunk.appendLE(UInt32(1))
                    chunk.appendLE(4.0.bitPattern)
                    chunk.appendLE(UInt32(1))
                    chunk.appendLE(current.bitPattern)
                }
                try file.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        let bytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize
        precondition(bytes == 480_000_000)

        func check(_ record: Recording) {
            precondition(record.startTicks == origin && record.detail == .blockValues && record.readings.count == count)
            guard let blocks = record.windowsBlocks, blocks.count == count else { preconditionFailure("missing block values") }
            for (index, reading) in record.readings.enumerated() {
                let offset = Int64(index) * 80_000
                let current = Double(index % 73) / 16
                let block = blocks[index]
                precondition(reading.time == Double(offset) / 10_000_000 && reading.voltage == 4 && reading.current == current)
                precondition(block.ticks == origin + offset && block.rawPointCount == 1 && block.firstReadingIndex == index)
                precondition(block.voltage == 4 && block.current == current + 0.125)
            }
        }
        do {
            let legacy = try Recording.load(source)
            check(legacy)
            try legacy.writeIOTPL(to: output)
        }
        try check(Recording.load(output))
        print("PASS: 10 million Windows block values, 480 MB legacy import and compressed round trip")
    }

    static func run(_ root: URL) throws {
        func file(_ name: String) -> URL { root.appendingPathComponent(name) }
        precondition(Recording.canOpen(file("会话.IOTLOG")) && Recording.canOpen(file("Windows.IoTpL")))
        precondition(!Recording.canOpen(file("recording.bin")) && !Recording.canOpen(URL(string: "https://example.com/sample.iotpl")!))
        func testFixture<T: FixedWidthInteger>(_ value: T, data: inout Data) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        let date: Int64 = 638_119_656_000_000_000
        var payload = Data()
        testFixture(UInt32(2), data: &payload)
        for (index, time) in [date, date + 80_000].enumerated() {
            let meanVoltage = index == 0 ? 4.0 : 7.0
            let meanCurrent = index == 0 ? 1.5 : 9.0
            for value in [time, Int64(bitPattern: meanVoltage.bitPattern), Int64(bitPattern: meanCurrent.bitPattern)] {
                testFixture(value, data: &payload)
            }
            for channel in [[4.0, 4.0], [1.0, 2.0]] {
                testFixture(UInt32(channel.count), data: &payload)
                for value in channel { testFixture(value.bitPattern, data: &payload) }
            }
        }
        var frame = Data(count: LZ4F_compressFrameBound(payload.count, nil))
        let length = frame.withUnsafeMutableBytes { output in
            payload.withUnsafeBytes { input in
                LZ4F_compressFrame(output.baseAddress, output.count, input.baseAddress, input.count, nil)
            }
        }
        precondition(LZ4F_isError(length) == 0)
        frame.removeLast(frame.count - length)
        try frame.write(to: file("sample.iotpl"))
        var embedded = Data("MZ".utf8) + frame
        testFixture(UInt64(frame.count), data: &embedded)
        embedded.append(contentsOf: "iotpower_samples_contain_here".utf8)
        try embedded.write(to: file("sample.exe"))

        let loaded = try Recording.load(file("sample.iotpl"))
        let fromExecutable = try Recording.load(file("sample.exe"))
        precondition(loaded.readings.count == 4 && fromExecutable.readings.count == 4)
        precondition(loaded.readings[1].time == 0.0001 && loaded.readings[1].power == 8)
        precondition(abs(loaded.readings[2].time - 0.008) < 1e-12)
        let cumulative = RecordingSummary(loaded).totals
        precondition(abs(cumulative.energy * 3600 - 7 * 9 * 0.008) < 1e-12)
        precondition(abs(cumulative.charge * 3600 - 9 * 0.008) < 1e-12)
        try legacyDiskRecording(root, countedPayload: payload, reference: loaded)

        let csv = "time,Voltage(V),Current(mA),raw voltage data(V),raw current data(mA)\r\n2024-11-28T18:00:00.0000000,4,1.5,4;4,1;2\r\n"
        try csv.write(to: file("windows.csv"), atomically: true, encoding: .utf8)
        let fromCSV = try Recording.load(file("windows.csv"))
        precondition(fromCSV.readings.count == 2 && fromCSV.readings[1].current == 2)
        try windowsCSVEdges(root)
        try streamedCSV(root)
        try pointCSVDetail(root)
        try windowsBlockRoundTrip(root)
        try overlappingWindowsBlocks(root)
        try recordedClockPrecision(root)
        try loaded.writeCSV(to: file("relative.csv"))
        try loaded.writeCSV(to: file("relative.csv"))
        let roundTrip = try Recording.load(file("relative.csv"))
        precondition(roundTrip.readings.count == 4 && roundTrip.readings[1].current == 2)

        let demo = Recording.example()
        var expected = Recording(name: "中文记录", readings: demo.readings, startTicks: date + 7)
        expected.readings.append(Reading(time: 3, voltage: 4, current: 2))
        let archive = file("中文记录.iotpl")
        try expected.writeIOTPL(to: archive)
        let raw = try Data(contentsOf: archive)
        enum WriteFailure: Error { case cancelled }
        do {
            try expected.writeAtomically(to: archive) { partial in
                try partial.write(contentsOf: Data("unfinished export".utf8))
                throw WriteFailure.cancelled
            }
            preconditionFailure("published a partial export")
        } catch WriteFailure.cancelled {
            let preserved = try Data(contentsOf: archive)
            precondition(preserved == raw)
        }
        var context: OpaquePointer?
        precondition(LZ4F_isError(LZ4F_createDecompressionContext(&context, UInt32(LZ4F_VERSION))) == 0)
        guard let context else { preconditionFailure("LZ4 context") }
        defer { LZ4F_freeDecompressionContext(context) }
        var decoded = Data(count: 512 * 1024)
        var consumed = raw.count
        var size = decoded.count
        let next = decoded.withUnsafeMutableBytes { output in
            raw.withUnsafeBytes { input in
                LZ4F_decompress(context, output.baseAddress, &size, input.baseAddress, &consumed, nil)
            }
        }
        precondition(next == 0 && consumed == raw.count)
        decoded.withUnsafeBytes {
            precondition($0.loadUnaligned(as: UInt32.self).littleEndian == 301)
            precondition($0.loadUnaligned(fromByteOffset: 4, as: Int64.self).littleEndian == date + 7)
            precondition($0.loadUnaligned(fromByteOffset: 28, as: UInt32.self).littleEndian == 80)
        }

        let windowsCSV = file("中文记录.csv")
        try expected.writeWindowsCSV(to: windowsCSV)
        let csvText = try String(contentsOf: windowsCSV, encoding: .utf8)
        precondition(csvText.contains(".0000007,"))
        for url in [archive, windowsCSV] {
            let restored = try Recording.load(url)
            precondition(restored.startTicks == expected.startTicks && restored.readings.count == expected.readings.count)
            for (actual, reference) in zip(restored.readings, expected.readings) {
                precondition(abs(actual.time - reference.time) < 1e-10)
                precondition(actual.voltage == reference.voltage && actual.current == reference.current)
            }
        }
        var stub = Data(count: 64)
        stub.replaceSubrange(0..<2, with: [0x4d, 0x5a])
        stub[60] = 64
        stub.append(contentsOf: [0x50, 0x45, 0, 0, 0, 0, 0, 0])
        let template = file("template.exe")
        let packaged = file("packaged.exe")
        let repackaged = file("repackaged.exe")
        try stub.write(to: template)
        try expected.writeWindowsExecutable(template: template, to: packaged)
        try expected.writeWindowsExecutable(template: packaged, to: repackaged)
        let firstEXE = try Data(contentsOf: packaged)
        let secondEXE = try Data(contentsOf: repackaged)
        precondition(firstEXE == secondEXE)
        let fromNewEXE = try Recording.load(repackaged)
        precondition(fromNewEXE.readings.count == expected.readings.count)
        do {
            try expected.writeWindowsExecutable(template: template, to: template)
            preconditionFailure("overwrote executable template")
        } catch RecordingError.overwritingTemplate {}

        do {
            expected.readings.append(Reading(time: .nan, voltage: 1, current: 1))
            try expected.writeIOTPL(to: archive)
            preconditionFailure("accepted NaN")
        } catch RecordingError.invalid {
            let stillThere = try Data(contentsOf: archive)
            precondition(stillThere == raw)
        }

        try frame.dropLast(3).write(to: file("truncated.iotpl"))
        do {
            _ = try Recording.load(file("truncated.iotpl"))
            preconditionFailure("accepted a truncated capture")
        } catch RecordingError.invalid {}
        print("PASS: Windows LZ4 capture, embedded record, Windows CSV, both export formats, preserved ticks, atomic overwrite and truncation")
    }

    private static func legacyDiskRecording(_ root: URL, countedPayload: Data, reference: Recording) throws {
        let source = root.appendingPathComponent("旧磁盘记录.IOTPS")
        let output = root.appendingPathComponent("旧记录转换.iotpl")
        let blocks = Data(countedPayload.dropFirst(4))
        precondition(Recording.canOpen(source))
        try blocks.write(to: source)
        let loaded = try Recording.load(source)
        precondition(loaded.detail == .raw && loaded.startTicks == reference.startTicks)
        precondition(loaded.readings.map(\.time) == reference.readings.map(\.time))
        precondition(loaded.readings.map(\.current) == reference.readings.map(\.current))
        try loaded.writeIOTPL(to: output)
        let converted = try Recording.decompress(Data(contentsOf: output))
        precondition(converted == countedPayload)

        for malformed in [Data(blocks.dropLast()), blocks + Data([0])] {
            try malformed.write(to: source)
            do {
                _ = try Recording.load(source)
                preconditionFailure("accepted an incomplete legacy record")
            } catch RecordingError.invalid {}
        }
        try Data().write(to: source)
        do {
            _ = try Recording.load(source)
            preconditionFailure("accepted an empty legacy record")
        } catch RecordingError.empty {}
        print("PASS: legacy Windows disk recording, exact block conversion, truncated tail and empty input")
    }

    private static func windowsCSVEdges(_ root: URL) throws {
        let header = "time,Voltage(V),Current(mA),raw voltage data(V),raw current data(mA)\r\n"
        let source = root.appendingPathComponent("windows-timestamp.csv")
        let export = root.appendingPathComponent("windows-timestamp-export.csv")
        let cases: [(String, Int64)] = [
            ("0001-01-01T00:00:00.0000000", 0),
            ("1582-10-10T23:59:59.7654321", 499_159_583_997_654_321),
            ("9999-12-31T23:59:59.9999999", Recording.maxTicks),
        ]
        for (timestamp, ticks) in cases {
            let text = header + "\(timestamp),4.5,1.25,4.5,1.25\r\n"
            try text.write(to: source, atomically: true, encoding: .utf8)
            let recording = try Recording.load(source)
            precondition(recording.startTicks == ticks && recording.readings.first?.current == 1.25)
            precondition(recording.recordedWallClock(at: 0) == timestamp.replacingOccurrences(of: "T", with: " "))
            try recording.writeWindowsCSV(to: export)
            let rewritten = try String(contentsOf: export, encoding: .utf8)
            precondition(rewritten == text)
        }
        for row in ["2024-11-28T00:00:00.0000000,4,5,1,25,4,5,1,25",
                    "1500-02-29T00:00:00.0000000,4.5,1.25,4.5,1.25"] {
            try (header + row + "\r\n").write(to: source, atomically: true, encoding: .utf8)
            do {
                _ = try Recording.load(source)
                preconditionFailure("accepted ambiguous columns or an invalid Gregorian date")
            } catch RecordingError.invalid {}
        }
        print("PASS: original Windows CSV timestamps from year 1 to year 9999 and ambiguous decimal columns")
    }

    private static func streamedCSV(_ root: URL) throws {
        let source = root.appendingPathComponent("streamed.csv")
        let header = "\u{FEFF}time_s,voltage_v,current_ma,power_mw\n"
        let first = "0,4,1,4"
        let second = "0.0001,4,2,8"
        let padding = String(repeating: "\n", count: 256 * 1024 - header.utf8.count - first.utf8.count - 1)
        for boundary in ["\r\n", "\u{0085}", "\u{2028}", "\u{2029}"] {
            // The first byte of the separator ends one chunk, and the rest arrives in the next chunk.
            let input = header + padding + first + boundary + second
            try input.write(to: source, atomically: true, encoding: .utf8)
            let result = try Recording.load(source)
            precondition(result.readings.map(\.time) == [0, 0.0001])
            precondition(result.readings.map(\.current) == [1, 2])
        }

        try (Data((header + first + "\n" + second).utf8) + Data([0xff])).write(to: source)
        do {
            _ = try Recording.load(source)
            preconditionFailure("accepted invalid UTF-8 after a valid row")
        } catch RecordingError.invalid {}

        let file = try FileHandle(forWritingTo: source)
        try file.truncate(atOffset: UInt64(Recording.maxCSVFileSize) + 1)
        try file.close()
        do {
            _ = try Recording.load(source)
            preconditionFailure("accepted an oversized CSV")
        } catch RecordingError.tooLarge {}
        print("PASS: streamed CSV chunk boundaries, strict UTF-8, final line and file size limit")
    }

    private static func pointCSVDetail(_ root: URL) throws {
        let source = root.appendingPathComponent("point-detail.csv")
        let readings = [Reading(time: 0, voltage: 4, current: 1),
                        Reading(time: 0.008, voltage: 4, current: 8),
                        Reading(time: 0.016, voltage: 4, current: 2),
                        Reading(time: 0.024, voltage: 4, current: 9)]
        let header = "time_s,voltage_v,current_ma,power_mw"
        for (detail, column) in [(RecordingDetail.raw, ",raw_sample"), (.blockValues, ",block_value"), (.unverified, "")] {
            try Recording(name: "Sparse", readings: readings, detail: detail).writeCSV(to: source)
            let csv = try String(contentsOf: source, encoding: .utf8)
            precondition(csv.hasPrefix(header + column + "\n"))
            let restored = try Recording.load(source)
            precondition(restored.detail == detail)
            precondition(restored.readings.map(\.current) == readings.map(\.current))
            precondition(restored.readings.map(\.time) == readings.map(\.time))
            let analysis = MeasurementAnalysis(restored.readings[...], sampleInterval: restored.detail.interval)
            let crossings = MeasurementAnalysis.crossings(in: restored.readings[...], at: 5,
                                                           sampleInterval: restored.detail.interval)
            let report = ReportMeasurements(restored.readings[...], sampleInterval: restored.detail.interval)
            let waveform = Waveform(restored.readings, signal: .current, duration: nil, position: 1,
                                    sampleInterval: restored.detail.interval)
            var segmentStarts: [Double] = []
            waveform.forEachTracePoint(columns: 480, positiveOnly: false) { point, start in
                if start { segmentStarts.append(point.time) }
            }
            if detail == .raw {
                precondition(analysis.effectiveDuration == 0 && analysis.charge == 0 && analysis.energy == 0)
                precondition(crossings.isEmpty && report.effectiveDuration == 0 && report.energy == 0)
                precondition(segmentStarts == readings.map(\.time))
            } else {
                precondition(abs(analysis.effectiveDuration - 0.024) < 1e-12 && crossings.count == 3)
                precondition(segmentStarts == [0] && report.effectiveDuration == analysis.effectiveDuration)
            }
        }
        for row in ["0,4,1,4", "0,4,1,4,0", "0,4,1,4,1,1"] {
            try (header + ",raw_sample\n" + row + "\n").write(to: source, atomically: true, encoding: .utf8)
            do {
                _ = try Recording.load(source)
                preconditionFailure("accepted an invalid raw sample marker")
            } catch RecordingError.invalid {}
        }
        print("PASS: point CSV preserves 10 kHz raw, block and unknown detail, sample gaps and reference crossings")
    }

    private static func windowsBlockRoundTrip(_ root: URL) throws {
        let input = root.appendingPathComponent("original-blocks.csv")
        let archive = root.appendingPathComponent("original-blocks.iotpl")
        let header = "time,Voltage(V),Current(mA),raw voltage data(V),raw current data(mA)\r\n"
        let csv = header + "2024-11-28T00:00:00.0000007,3.1,11.5,4;5,1;2\r\n"
            + "2024-11-28T00:00:00.0002007,6.2,22,6;7,3;4\r\n"
            + "2024-11-28T00:00:00.0080007,4,40,,\r\n"
        try csv.write(to: input, atomically: true, encoding: .utf8)
        let original = try Recording.load(input)
        let summary = RecordingSummary(original)
        precondition(summary.recentBlocks.map(\.current) == [11.5, 22, 40])
        let expectedCharge = (22.0 * 0.0002 + 40.0 * 0.0078) / 3600
        let expectedEnergy = (6.2 * 22.0 * 0.0002 + 4.0 * 40.0 * 0.0078) / 3600
        precondition(abs(summary.totals.charge - expectedCharge) < 1e-15)
        precondition(abs(summary.totals.energy - expectedEnergy) < 1e-15)
        try original.writeIOTPL(to: archive)
        let binary = try Recording.load(archive)
        try binary.writeWindowsCSV(to: input)

        let restored = try Recording.load(input)
        for roundTrip in [binary, restored] {
            precondition(roundTrip.windowsBlocks?.map(\.rawPointCount) == [2, 2, 0])
            precondition(roundTrip.windowsBlocks?.map(\.ticks) == original.windowsBlocks?.map(\.ticks))
            precondition(roundTrip.windowsBlocks?.map(\.voltage.bitPattern) == original.windowsBlocks?.map(\.voltage.bitPattern))
            precondition(roundTrip.windowsBlocks?.map(\.current.bitPattern) == original.windowsBlocks?.map(\.current.bitPattern))
            precondition(roundTrip.readings.map(\.current) == [1, 2, 3, 4, 40])
            precondition(RecordingSummary(roundTrip).totals == summary.totals)
        }

        var edited = binary
        edited.readings.removeLast()
        precondition(edited.windowsBlocks == nil)
        try edited.writeIOTPL(to: archive)
        let editedResult = try Recording.load(archive)
        precondition(editedResult.windowsBlocks?.map(\.rawPointCount) == [4])
        precondition(editedResult.readings.map(\.current) == [1, 2, 3, 4])

        let count = 9_001
        let voltage = Array(repeating: "4.25", count: count).joined(separator: ";")
        let current = Array(repeating: "-0.25", count: count).joined(separator: ";")
        let largeBlock = header + "2024-11-28T00:00:00.0000007,4.25,-0.25,\(voltage),\(current)\r\n"
        try largeBlock.write(to: input, atomically: true, encoding: .utf8)
        try Recording.load(input).writeIOTPL(to: archive)
        let chunked = try Recording.load(archive)
        precondition(chunked.windowsBlocks?.map(\.rawPointCount) == [count])
        precondition(chunked.readings.count == count && chunked.readings.allSatisfy {
            $0.voltage == 4.25 && $0.current == -0.25
        })
        print("PASS: original Windows block boundaries, means, empty arrays and totals survive re-export")
    }

    private static func overlappingWindowsBlocks(_ root: URL) throws {
        let origin: Int64 = 638_465_107_200_000_007
        let offsets: [Int64] = [0, 2_500, 2_500, 12_000]
        let channels: [[Double]] = [[1, 2, 3, 4, 5], [11, 12, 13], [21, 22], [31, 32]]
        var payload = Data()
        for (index, offset) in offsets.enumerated() {
            let currents = channels[index]
            payload.appendLE(origin + offset)
            payload.appendLE((4 + Double(index)).bitPattern)
            payload.appendLE((80 + Double(index)).bitPattern)
            payload.appendLE(UInt32(currents.count))
            for _ in currents { payload.appendLE(4.0.bitPattern) }
            payload.appendLE(UInt32(currents.count))
            for current in currents { payload.appendLE(current.bitPattern) }
        }
        let disk = root.appendingPathComponent("overlapping.iotps")
        let archive = root.appendingPathComponent("overlapping.iotpl")
        let csv = root.appendingPathComponent("overlapping.csv")
        try payload.write(to: disk)
        let original = try Recording.load(disk)
        try original.writeIOTPL(to: archive)
        try original.writeWindowsCSV(to: csv)
        let decompressed = try Recording.decompress(Data(contentsOf: archive))
        precondition(decompressed.dropFirst(4).elementsEqual(payload))

        for record in [original, try Recording.load(archive), try Recording.load(csv)] {
            precondition(record.startTicks == origin && record.windowsBlocks?.map(\.ticks) == offsets.map { origin + $0 })
            precondition(record.windowsBlocks?.map(\.rawPointCount) == [5, 3, 2, 2])
            precondition(record.readings.map(\.current) == channels.flatMap { $0 })
            let ticks = record.readings.map { Int64(($0.time * Double(Recording.ticksPerSecond)).rounded()) }
            precondition(ticks == [0, 500, 1_000, 1_500, 2_000, 2_500, 2_500, 2_500, 2_500, 3_500, 12_000, 13_000])
            precondition(record.recordedWallClock(at: 4)?.hasSuffix(".0002007") == true)
            precondition(record.recordedWallClock(at: 7)?.hasSuffix(".0002507") == true)
            precondition(record.recordedWallClock(at: 9)?.hasSuffix(".0003507") == true)
        }
        let header = "time,Voltage(V),Current(mA),raw voltage data(V),raw current data(mA)\n"
        let boundary = header + "9999-12-31T23:59:59.9997999,4,1,4;4;4;4,1;2;3;4\n"
            + "9999-12-31T23:59:59.9999999,4,5,4,5\n"
        try boundary.write(to: csv, atomically: true, encoding: .utf8)
        let endOfCalendar = try Recording.load(csv)
        try endOfCalendar.writeIOTPL(to: archive)
        let last = try Recording.load(archive)
        precondition(last.windowsBlocks?.last?.ticks == Recording.maxTicks)
        precondition(last.recordedWallClock(at: 3) == "9999-12-31 23:59:59.9999499")
        precondition(last.recordedWallClock(at: 4) == "9999-12-31 23:59:59.9999999")
        print("PASS: overlapping and coincident Windows blocks preserve ordered readings, precise times, and original export bytes")
    }

    private static func recordedClockPrecision(_ root: URL) throws {
        let input = root.appendingPathComponent("clock-precision.csv")
        let output = root.appendingPathComponent("clock-precision.iotpl")
        let csvOutput = root.appendingPathComponent("clock-precision-export.csv")
        let header = "time,Voltage(V),Current(mA),raw voltage data(V),raw current data(mA)\r\n"
        let csv = header + "0001-01-01T00:00:00.0000007,4,1,,\r\n"
            + "2024-11-28T23:59:59.9999007,4,2,4;4,1;3\r\n"
            + "9999-12-31T23:59:59.9999999,4,3,,\r\n"
        try csv.write(to: input, atomically: true, encoding: .utf8)
        let source = try Recording.load(input)
        try source.writeIOTPL(to: output)
        try source.writeWindowsCSV(to: csvOutput)
        let reopened = try Recording.load(output)
        let reopenedCSV = try Recording.load(csvOutput)
        let expected = [
            "0001-01-01 00:00:00.0000007",
            "2024-11-28 23:59:59.9999007",
            "2024-11-29 00:00:00.0000007",
            "9999-12-31 23:59:59.9999999",
        ]
        for record in [source, reopened, reopenedCSV] {
            precondition(record.readings.indices.compactMap { record.recordedWallClock(at: $0) } == expected)
        }
        let relative = Recording(name: "Elapsed only", readings: source.readings)
        precondition(relative.recordedWallClock(at: 0) == nil)
        print("PASS: exact original wall-clock timestamps at sub-millisecond, midnight and DateTime boundaries")
    }
}
