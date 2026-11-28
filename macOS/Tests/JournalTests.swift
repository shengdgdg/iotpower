import Foundation

struct JournalTests {
    static func run(_ root: URL) throws {
        let directory = root
            .appendingPathComponent("history", isDirectory: true)
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        var journal: CaptureJournal? = try CaptureJournal(name: "CC", started: started, segmentDuration: 1, directory: directory,
                                                          model: .cc)
        try journal?.append([Reading(time: 0, voltage: 4, current: 2)])
        let firstPending = journal!.latestURL!
        precondition(firstPending.deletingPathExtension().pathExtension == "partial")
        try journal?.append([Reading(time: 2, voltage: 5, current: 3), Reading(time: 2.0001, voltage: 5, current: 4)])
        let firstComplete = firstPending.deletingPathExtension().deletingPathExtension().appendingPathExtension("iotlog")
        let first = try Recording.load(firstComplete)
        precondition(first.readings.count == 1 && first.startTicks == Recording.wallClockTicks(started))
        precondition(first.instrument == Recording.Instrument(model: .cc, firmwareVersion: nil))

        let secondPending = journal!.latestURL!
        journal?.noteFirmwareVersion("corrupt")
        journal?.noteFirmwareVersion("1.3.2")
        journal?.noteFirmwareVersion("9.9.9")
        let firstUpdated = try Recording.load(firstComplete)
        precondition(firstUpdated.instrument == Recording.Instrument(model: .cc, firmwareVersion: "1.3.2"))
        journal = nil
        let truncatedPart = try FileHandle(forWritingTo: secondPending)
        try truncatedPart.seekToEnd()
        try truncatedPart.write(contentsOf: Data(repeating: 0, count: 13))
        try truncatedPart.close()
        let recovered = try Recording.load(secondPending)
        precondition(recovered.readings.count == 2)
        precondition(recovered.readings[0].time == 0 && abs(recovered.readings[1].time - 0.0001) < 1e-12)
        precondition(recovered.startTicks == Recording.wallClockTicks(started) + 20_000_000)
        precondition(recovered.readings[1].power == 20)
        precondition(recovered.instrument == firstUpdated.instrument)

        let grouped = try CaptureJournal.history(in: directory)
        precondition(grouped.count == 1, "expected one session, got \(grouped.count)")
        precondition(grouped[0].segments.map(\.url.lastPathComponent) == [firstComplete.lastPathComponent, secondPending.lastPathComponent])
        precondition(grouped[0].interrupted && grouped[0].bounds == 0...2.0001)
        let spanning = try grouped[0].read(0...2)
        precondition(spanning.readings.map(\.time) == [0, 2] && spanning.readings.map(\.current) == [2, 3])
        precondition(spanning.startTicks == Recording.wallClockTicks(started))
        precondition(spanning.instrument == firstUpdated.instrument)
        let cropped = try grouped[0].read(1.5...2.0001)
        precondition(cropped.readings.count == 2 && cropped.readings[0].time == 0)
        precondition(cropped.startTicks == recovered.startTicks && cropped.readings[1].time == recovered.readings[1].time)
        do {
            _ = try grouped[0].read(0.25...1.75)
            preconditionFailure("found samples in recording gap")
        } catch RecordingError.empty {}

        let complete = secondPending.deletingPathExtension().deletingPathExtension().appendingPathExtension("iotlog")
        try FileManager.default.moveItem(at: secondPending, to: complete)
        do {
            _ = try Recording.load(complete)
            preconditionFailure("accepted truncated finalized segment")
        } catch RecordingError.invalid {}
        let stress = try CaptureJournal(name: "Replay", started: started, segmentDuration: 300, directory: directory)
        for block in 0..<750 {
            let batch = (0..<800).map { point in
                Reading(time: Double(block * 800 + point) * Recording.sampleInterval, voltage: 4, current: 2)
            }
            try stress.append(batch)
        }
        try stress.finish()
        guard let saved = stress.latestURL else { preconditionFailure("journal lost replay") }
        let replay = try Recording.load(saved)
        precondition(replay.readings.count == 600_000 && replay.readings.last?.power == 8)
        let replaySession = try CaptureJournal.history(in: directory).first { $0.segments[0].url.lastPathComponent == saved.lastPathComponent }
        let tailStart = 599_995.0 * Recording.sampleInterval
        let tailEnd = 599_999.0 * Recording.sampleInterval
        let tail = try replaySession!.read(tailStart...tailEnd)
        precondition(tail.readings.count == 5 && tail.readings[0].time == 0 && tail.readings[4].time == tailEnd - tailStart)

        let legacy = directory.appendingPathComponent("Legacy.iotlog")
        var bytes = Data("IOTLOG01".utf8)
        bytes.appendLE(Recording.wallClockTicks(started))
        bytes.appendLE(0.5.bitPattern)
        bytes.appendLE(12.0.bitPattern)
        bytes.appendLE(34.0.bitPattern)
        try bytes.write(to: legacy)
        let old = try Recording.load(legacy)
        let oldSession = try CaptureJournal.history(in: directory).first { $0.segments[0].url.lastPathComponent == legacy.lastPathComponent }
        let oldSlice = try oldSession!.read(0.5...0.5)
        precondition(old.readings.count == 1 && oldSlice.startTicks == old.startTicks && oldSlice.readings[0].power == 408)
        precondition(old.instrument == nil && oldSlice.instrument == nil)
        let priorSession = UUID().uuidString
        for version in [2, 3] {
            var oldHeader = Data("IOTLOG0\(version)".utf8)
            oldHeader.appendLE(Recording.wallClockTicks(started))
            oldHeader.append(contentsOf: priorSession.utf8)
            if version == 3 { oldHeader.append(RecordingDetail.blockValues.rawValue) }
            oldHeader.append(bytes.dropFirst(16))
            let oldURL = root.appendingPathComponent("Legacy-\(version).iotlog")
            try oldHeader.write(to: oldURL)
            let loaded = try Recording.load(oldURL)
            precondition(loaded.readings.first?.power == 408 && loaded.instrument == nil)
            precondition(loaded.detail == (version == 2 ? .raw : .blockValues))
        }
        let corruptOptionalMetadata = root.appendingPathComponent("Damaged-version.iotlog")
        var corruptHeader = try Data(contentsOf: firstComplete)
        corruptHeader[54] = 0
        try corruptHeader.write(to: corruptOptionalMetadata)
        let withCorruptVersion = try Recording.load(corruptOptionalMetadata)
        precondition(withCorruptVersion.readings.first?.power == 8)
        precondition(withCorruptVersion.instrument == Recording.Instrument(model: .cc, firmwareVersion: nil))

        do {
            try stress.append([Reading(time: tailStart, voltage: 4, current: 2)])
            preconditionFailure("accepted a backwards timestamp")
        } catch RecordingError.invalid {}
        try liveSnapshot(root)
        try emptyInterruptedSegment(root)
        print("PASS: journal rotation, interruption recovery, old headers, late firmware, bounded snapshots and long replay")
    }

    private static func emptyInterruptedSegment(_ root: URL) throws {
        let directory = root.appendingPathComponent("interrupted-tail")
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        var journal: CaptureJournal? = try CaptureJournal(name: "Interrupted", started: started, segmentDuration: 1,
                                                         directory: directory, model: .cc, firmwareVersion: "1.3.2")
        try journal?.append([Reading(time: 0, voltage: 4, current: 1), Reading(time: 0.0001, voltage: 4, current: 3)])
        try journal?.append([Reading(time: 2, voltage: 5, current: 2), Reading(time: 2.0001, voltage: 5, current: 6)])
        try journal?.append([Reading(time: 4, voltage: 3, current: 80)])
        guard let pending = journal?.latestURL else { preconditionFailure("missing tail segment") }
        journal = nil

        let tail = try Data(contentsOf: pending)
        let headerLength = tail.count - 24
        let truncated = directory.appendingPathComponent("000 Interrupted.partial.iotlog")
        try FileManager.default.moveItem(at: pending, to: truncated)
        for bytesWritten in [0, 13] {
            let incomplete = Data(tail.prefix(headerLength + bytesWritten))
            try incomplete.write(to: truncated, options: .atomic)
            let sessions = try CaptureJournal.history(in: directory)
            precondition(sessions.count == 1)
            let session = sessions[0]
            precondition(session.interrupted && session.segments.count == 3)
            precondition(session.segments.first?.metadata?.bounds == 0...0.0001)
            precondition(session.segments.last?.url.lastPathComponent == truncated.lastPathComponent)
            precondition(session.segments.last?.metadata?.bounds == nil)
            precondition(session.bounds == 0...2.0001)
            let recovered = try session.read(0...2.0001)
            precondition(recovered.readings.map(\.time) == [0, 0.0001, 2, 2.0001])
            precondition(recovered.readings.map(\.current) == [1, 3, 2, 6])
            precondition(recovered.startTicks == Recording.wallClockTicks(started))
            precondition(recovered.instrument == Recording.Instrument(model: .cc, firmwareVersion: "1.3.2"))
            precondition(abs(RecordingSummary(recovered).totals.energy * 3600 - 40) < 1e-10)
            let retained = try Data(contentsOf: truncated)
            precondition(retained == incomplete)
        }
        print("PASS: an empty interrupted tail preserves earlier history ranges, readings, instrument and energy")
    }

    private static func liveSnapshot(_ root: URL) throws {
        let path = root.appendingPathComponent("live-index")
        let journal = try CaptureJournal(name: "Rotation", started: Date(), segmentDuration: 1, directory: path, model: .pro)
        try journal.append([Reading(time: 0, voltage: 1, current: 1)])
        let old = journal.snapshot
        try journal.append([Reading(time: 0.5, voltage: 1, current: 2)])
        let grown = try old.readings(in: 0...3)
        precondition(grown.map(\.time) == [0])
        try journal.append([Reading(time: 2, voltage: 1, current: 3)])
        precondition(!FileManager.default.fileExists(atPath: old.segments[0].url.path))
        let rotated = try old.readings(in: 0...3)
        let current = try journal.snapshot.readings(in: 0.5...2)
        precondition(rotated.map(\.time) == [0] && current.map(\.time) == [0.5, 2])
        try journal.finish()
    }
}
