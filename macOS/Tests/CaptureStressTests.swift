import Darwin
import Foundation

struct CaptureStressTests {
    static func run(_ root: URL, simplify: Bool) async throws {
        let name = simplify ? "simple" : "raw"
        let directory = root.appendingPathComponent(name, isDirectory: true)
        let representedSeconds = 900
        let pointsPerBatch = 800
        let batches = representedSeconds * 10_000 / pointsPerBatch
        let options = CaptureOptions(segmentDuration: 300, simplify: simplify)
        let collector = try CaptureCollector(name: name, options: options, directory: directory)
        let started = ProcessInfo.processInfo.systemUptime
        var missing: UInt64 = 0
        for batch in 0..<batches {
            if batch % 1000 == 999 {
                missing += 1
                continue
            }
            let samples = (0..<pointsPerBatch).map { offset in
                let index = batch * pointsPerBatch + offset
                return Reading(time: Double(index) * Recording.sampleInterval, voltage: 4.2,
                               current: offset == 13 ? 600 : 8)
            }
            try await collector.append(samples, dropped: missing) { _ in }
        }
        let finished = collector.finish(dropped: missing, error: nil)
        precondition(finished.issue == nil && finished.recording?.detail == options.detail)
        let history = try CaptureJournal.history(in: directory)
        precondition(history.count == 1 && history[0].segments.count == 3 && !history[0].interrupted)

        let sizes = try history[0].segments.map { segment in
            try segment.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        }
        let bytes = sizes.reduce(0, +)
        let countOnDisk = sizes.reduce(0) { $0 + ($1 - 53) / 24 }
        let expectedInput = (batches - Int(missing)) * pointsPerBatch
        let expectedStored = simplify ? expectedInput / Recording.blockSize : expectedInput
        precondition(collector.count == expectedInput && countOnDisk == expectedStored)
        precondition(finished.droppedFrames == missing)
        let window = try history[0].read(299.98...300.02)
        precondition(window.readings.first?.time == 0 && window.readings.count > 2 && window.detail == options.detail)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        print("\(name) represented_s=\(representedSeconds) elapsed_s=\(String(format: "%.3f", elapsed)) peak_rss_bytes=\(usage.ru_maxrss) disk_bytes=\(bytes) input_points=\(collector.count) stored=\(countOnDisk) count_difference=\(countOnDisk - expectedStored) missing_batches=\(missing)")
    }
}
