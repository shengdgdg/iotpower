import Foundation

struct CaptureHistoryEntry: Identifiable {
    let url: URL
    let modified: Date
    let metadata: CaptureJournal.Metadata?
    var committedCount: Int? = nil

    var id: URL { url }
    var interrupted: Bool { url.deletingPathExtension().pathExtension == "partial" }
    var name: String {
        let base = url.deletingPathExtension()
        return (interrupted ? base.deletingPathExtension() : base).lastPathComponent
    }
}

struct CaptureHistorySession: Identifiable {
    let segments: [CaptureHistoryEntry]

    var id: String { segments[0].metadata?.session?.uuidString ?? segments[0].url.path }
    var name: String { segments[0].name }
    var modified: Date { segments.map(\.modified).max() ?? .distantPast }
    var interrupted: Bool { segments.contains(where: \.interrupted) }
    var detail: RecordingDetail? { segments.first?.metadata?.detail }
    var instrument: Recording.Instrument? {
        let instruments = segments.reversed().lazy.compactMap { $0.metadata?.instrument }
        return instruments.first { $0.firmwareVersion != nil } ?? instruments.first
    }
    var bounds: ClosedRange<Double>? {
        guard let first = segments.lazy.compactMap({ $0.metadata?.bounds }).first,
              let last = segments.reversed().lazy.compactMap({ $0.metadata?.bounds }).first else { return nil }
        return first.lowerBound...last.upperBound
    }

    func read(_ range: ClosedRange<Double>) throws -> Recording {
        var samples = try readings(in: range)
        guard let origin = samples.first?.time, let ticks = segments.first?.metadata?.startTicks else {
            throw RecordingError.empty
        }
        for index in samples.indices {
            let reading = samples[index]
            samples[index] = Reading(time: reading.time - origin, voltage: reading.voltage, current: reading.current)
        }
        return Recording(name: name, readings: samples, startTicks: try CaptureJournal.shiftedTicks(ticks, by: origin),
                         detail: detail ?? .unverified, instrument: instrument)
    }

    func readings(in range: ClosedRange<Double>, limit: Int = Recording.maxReadings,
                  prefix: Bool = false) throws -> [Reading] {
        var samples: [Reading] = []
        for segment in segments {
            if prefix && samples.count == limit { break }
            try Task.checkCancellation()
            guard let metadata = segment.metadata, let bounds = metadata.bounds, bounds.overlaps(range) else { continue }
            guard metadata.detail == detail, metadata.startTicks == segments.first?.metadata?.startTicks else {
                throw RecordingError.invalid
            }
            let slice = try CaptureJournal.read(segment, within: range, expected: metadata, limit: limit - samples.count,
                                                prefix: prefix)
            guard let first = slice.first else { continue }
            guard samples.last.map({ $0.time <= first.time }) != false else { throw RecordingError.invalid }
            samples.append(contentsOf: slice)
        }
        return samples
    }
}

final class CaptureJournal {
    static let fileExtension = "iotlog"
    private static let legacyMagic = Data("IOTLOG01".utf8)
    private static let sessionMagic = Data("IOTLOG02".utf8)
    private static let detailMagic = Data("IOTLOG03".utf8)
    private static let instrumentMagic = Data("IOTLOG04".utf8)
    private static let recordLength = 24
    private static let legacyHeaderLength = 16
    private static let sessionHeaderLength = legacyHeaderLength + 36
    private static let detailHeaderLength = sessionHeaderLength + 1
    private static let firmwareOffset = detailHeaderLength + 1
    private static let firmwareLength = 5
    // Stable on-disk model codes are the one-based positions in this list.
    private static let models: [OutputModel] = [.v1, .cc, .pro, .plus]

    let directory: URL
    private let name: String
    private let startTicks: Int64
    private let session = UUID()
    private let segmentDuration: Double
    private let detail: RecordingDetail
    private let model: OutputModel?
    private var firmwareVersion: String?
    private var segmentStart: Double?
    private var segmentCount = 0
    private var nextSync = 0.0
    private var current: FileHandle?
    private var currentURL: URL?
    private var lastTime = -Double.infinity
    private var completed: [CaptureHistoryEntry] = []
    private(set) var latestURL: URL?

    init(name: String, started: Date, segmentDuration: Double, directory: URL, detail: RecordingDetail = .raw,
         model: OutputModel? = nil, firmwareVersion: String? = nil) throws {
        self.directory = directory
        let name = String(name.filter { $0.isLetter || $0.isNumber || " -_".contains($0) }.prefix(36))
        self.name = name.isEmpty ? "IoT Power" : name
        self.startTicks = Recording.wallClockTicks(started)
        self.segmentDuration = segmentDuration
        self.detail = detail
        self.model = model
        self.firmwareVersion = firmwareVersion.flatMap { decodeFirmwareVersion(Array($0.utf8)[...]) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? current?.close() }

    static func historyDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("local.iotpower.monitor/Recordings", isDirectory: true)
    }

    static func history(in directory: URL? = nil) throws -> [CaptureHistorySession] {
        let directory = try directory ?? historyDirectory()
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }

        let entries: [CaptureHistoryEntry] = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ).compactMap { url in
            guard url.pathExtension == fileExtension,
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let size = values.fileSize, size >= legacyHeaderLength + recordLength else { return nil }
            let metadata = try? metadata(at: url)
            return CaptureHistoryEntry(url: url, modified: values.contentModificationDate ?? .distantPast,
                                       metadata: metadata)
        }
        return Dictionary(grouping: entries, by: { $0.metadata?.session?.uuidString ?? $0.url.path })
            .values.map { entries in
                CaptureHistorySession(segments: entries.sorted {
                    ($0.metadata?.bounds?.lowerBound ?? .infinity, $0.url.path) <
                    ($1.metadata?.bounds?.lowerBound ?? .infinity, $1.url.path)
                })
            }.sorted { $0.modified > $1.modified }
    }

    func append(_ readings: [Reading]) throws {
        guard let first = readings.first else { return }
        guard readings.count <= Recording.maxReadings else { throw RecordingError.tooLarge }
        var encoded = Data(capacity: readings.count * Self.recordLength)
        var previous = lastTime
        for sample in readings {
            guard sample.isValid, sample.time >= previous else { throw RecordingError.invalid }
            encoded.appendLE(sample.time.bitPattern)
            encoded.appendLE(sample.voltage.bitPattern)
            encoded.appendLE(sample.current.bitPattern)
            previous = sample.time
        }
        if let segmentStart,
           first.time - segmentStart >= segmentDuration || segmentCount + readings.count > Recording.maxReadings {
            try finish()
        }
        if current == nil { try startSegment(at: first.time) }
        guard let current else { throw RecordingError.invalid }
        try current.write(contentsOf: encoded)
        lastTime = previous
        segmentCount += readings.count
        if first.time >= nextSync {
            try current.synchronize()
            nextSync = first.time + 1
        }
    }

    func finish() throws {
        guard let current, let currentURL else { return }
        try current.synchronize()
        try current.close()
        self.current = nil
        self.currentURL = nil
        if segmentCount == 0 {
            try FileManager.default.removeItem(at: currentURL)
        } else {
            let output = Self.finalizedURL(currentURL)
            try FileManager.default.moveItem(at: currentURL, to: output)
            latestURL = output
            if let segment = snapshotEntry(output) { completed.append(segment) }
        }
        segmentCount = 0
        segmentStart = nil
    }

    var snapshot: CaptureHistorySession {
        var segments = completed
        if let currentURL, let entry = snapshotEntry(currentURL) { segments.append(entry) }
        return CaptureHistorySession(segments: segments)
    }

    func noteFirmwareVersion(_ version: String) {
        guard model != nil, firmwareVersion == nil,
              decodeFirmwareVersion(Array(version.utf8)[...]) != nil else { return }
        firmwareVersion = version
        let files = completed.map(\.url) + (currentURL.map { [$0] } ?? [])
        for url in files {
            do {
                let header = try FileHandle(forUpdating: url)
                defer { try? header.close() }
                let prefix = try header.read(upToCount: Self.firmwareOffset) ?? Data()
                guard prefix.count == Self.firmwareOffset, prefix.starts(with: Self.instrumentMagic),
                      prefix[Self.legacyHeaderLength..<Self.sessionHeaderLength].elementsEqual(session.uuidString.utf8)
                else { continue }
                try header.seek(toOffset: UInt64(Self.firmwareOffset))
                try header.write(contentsOf: Data(version.utf8))
                try header.synchronize()
            } catch {
                // The optional version is confined to its own header field. Samples remain readable.
                continue
            }
        }
    }

    private var instrument: Recording.Instrument? {
        model.map { Recording.Instrument(model: $0, firmwareVersion: firmwareVersion) }
    }

    private func snapshotEntry(_ url: URL) -> CaptureHistoryEntry? {
        guard let segmentStart, segmentCount > 0 else { return nil }
        let metadata = Metadata(session: session, startTicks: startTicks, bounds: segmentStart...lastTime, detail: detail,
                                instrument: instrument)
        return CaptureHistoryEntry(url: url, modified: .distantPast, metadata: metadata, committedCount: segmentCount)
    }

    private static func finalizedURL(_ url: URL) -> URL {
        url.deletingPathExtension().deletingPathExtension().appendingPathExtension(fileExtension)
    }

    private func startSegment(at time: Double) throws {
        let date = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let filename = "\(name) \(date) \(UUID().uuidString.prefix(8))"
        let url = directory.appendingPathComponent(filename).appendingPathExtension("partial")
            .appendingPathExtension(Self.fileExtension)
        let modelCode = model.flatMap { Self.models.firstIndex(of: $0) }.map { UInt8($0 + 1) }
        var header = modelCode == nil ? Self.detailMagic : Self.instrumentMagic
        header.appendLE(startTicks)
        header.append(contentsOf: session.uuidString.utf8)
        header.append(detail.rawValue)
        if let modelCode {
            header.append(modelCode)
            header.append(firmwareVersion.map { Data($0.utf8) } ?? Data(repeating: 0, count: Self.firmwareLength))
        }
        try header.write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.seekToEnd()
        } catch {
            try? handle.close()
            throw error
        }
        current = handle
        currentURL = url
        latestURL = url
        segmentStart = time
        nextSync = time + 1
    }

    struct Metadata {
        let session: UUID?
        let startTicks: Int64
        let bounds: ClosedRange<Double>?
        let detail: RecordingDetail
        let instrument: Recording.Instrument?
    }

    private struct Index {
        let metadata: Metadata
        let offset: Int
        let count: Int

        func read(_ buffer: UnsafeRawBufferPointer, range: ClosedRange<Double>? = nil,
                  limit: Int = Recording.maxReadings, prefix: Bool = false) throws -> [Reading] {
            func boundary(_ time: Double, includingEqual: Bool) -> Int {
                var low = 0
                var high = count
                while low < high {
                    let middle = low + (high - low) / 2
                    let current = CaptureJournal.reading(buffer, at: offset + middle * CaptureJournal.recordLength).time
                    if current < time || (includingEqual && current == time) { low = middle + 1 }
                    else { high = middle }
                }
                return low
            }
            let first = range.map { boundary($0.lowerBound, includingEqual: false) } ?? 0
            let upper = range.map { boundary($0.upperBound, includingEqual: true) } ?? count
            let end = prefix ? min(upper, first + limit) : upper
            guard first <= end else { throw RecordingError.invalid }
            guard end - first <= limit else { throw RecordingError.tooLarge }
            var output: [Reading] = []
            output.reserveCapacity(end - first)
            var previous = -Double.infinity
            for index in first..<end {
                let value = CaptureJournal.reading(buffer, at: offset + index * CaptureJournal.recordLength)
                guard value.isValid, value.time >= previous, range?.contains(value.time) != false
                else { throw RecordingError.invalid }
                output.append(value)
                previous = value.time
            }
            return output
        }
    }

    private static func index(_ buffer: UnsafeRawBufferPointer, recovering: Bool, committedCount: Int? = nil) throws -> Index {
        guard buffer.count >= legacyHeaderLength else { throw RecordingError.invalid }
        let marker = Data(buffer.prefix(detailMagic.count))
        let session: UUID?
        let detail: RecordingDetail
        var instrument: Recording.Instrument?
        let offset: Int
        if marker == detailMagic || marker == sessionMagic || marker == instrumentMagic {
            switch marker {
            case instrumentMagic: offset = firmwareOffset + firmwareLength
            case detailMagic: offset = detailHeaderLength
            default: offset = sessionHeaderLength
            }
            guard buffer.count >= offset,
                  let id = UUID(uuidString: String(decoding: buffer[legacyHeaderLength..<sessionHeaderLength], as: UTF8.self))
            else { throw RecordingError.invalid }
            session = id
            if marker != sessionMagic {
                guard let value = RecordingDetail(rawValue: buffer[sessionHeaderLength]) else { throw RecordingError.invalid }
                detail = value
            } else {
                detail = .raw
            }
            if marker == instrumentMagic {
                let code = Int(buffer[detailHeaderLength]) - 1
                if models.indices.contains(code) {
                    let version = decodeFirmwareVersion(Array(buffer[firmwareOffset..<offset])[...])
                    instrument = Recording.Instrument(model: models[code], firmwareVersion: version)
                }
            }
        } else {
            guard marker == legacyMagic else { throw RecordingError.invalid }
            offset = legacyHeaderLength
            session = nil
            detail = .raw
        }

        let ticks = buffer.loadUnaligned(fromByteOffset: detailMagic.count, as: Int64.self).littleEndian
        let size = buffer.count - offset
        let available = size / recordLength
        guard (0...Recording.maxTicks).contains(ticks),
              committedCount.map({ $0 <= available }) ?? (recovering || size.isMultiple(of: recordLength))
        else { throw RecordingError.invalid }
        var count = committedCount ?? available
        guard count <= Recording.maxReadings else { throw RecordingError.tooLarge }
        var bounds: ClosedRange<Double>?
        if count > 0 {
            let first = reading(buffer, at: offset)
            let last = reading(buffer, at: offset + (count - 1) * recordLength)
            let previous = count > 1 ? reading(buffer, at: offset + (count - 2) * recordLength).time : first.time
            if !last.isValid || last.time < previous {
                guard recovering else { throw RecordingError.invalid }
                count -= 1
            }
            if count > 0 {
                let final = reading(buffer, at: offset + (count - 1) * recordLength)
                guard first.isValid, final.isValid, final.time >= first.time else { throw RecordingError.invalid }
                bounds = first.time...final.time
            }
        }
        return Index(metadata: Metadata(session: session, startTicks: ticks, bounds: bounds, detail: detail, instrument: instrument),
                     offset: offset, count: count)
    }

    static func decode(_ bytes: Data, recovering: Bool) throws -> ([Reading], Int64?, RecordingDetail, Recording.Instrument?) {
        try bytes.withUnsafeBytes { buffer in
            let index = try index(buffer, recovering: recovering)
            var samples = try index.read(buffer)
            let origin = samples.first?.time ?? 0
            for index in samples.indices {
                let value = samples[index]
                samples[index] = Reading(time: value.time - origin, voltage: value.voltage, current: value.current)
            }
            return (samples, try shiftedTicks(index.metadata.startTicks, by: origin), index.metadata.detail, index.metadata.instrument)
        }
    }

    fileprivate static func read(_ entry: CaptureHistoryEntry, within range: ClosedRange<Double>, expected: Metadata,
                                 limit: Int, prefix: Bool = false) throws -> [Reading] {
        func read(_ url: URL) throws -> [Reading] {
            try withSegment(url, committedCount: entry.committedCount) { buffer, index in
                guard index.metadata.session == expected.session, index.metadata.startTicks == expected.startTicks,
                      index.metadata.detail == expected.detail else {
                    throw RecordingError.invalid
                }
                return try index.read(buffer, range: range, limit: limit, prefix: prefix)
            }
        }
        do {
            return try read(entry.url)
        } catch {
            // A live snapshot may refer to a partial file that has since rotated.
            guard entry.committedCount != nil, entry.interrupted,
                  !FileManager.default.fileExists(atPath: entry.url.path) else { throw error }
            return try read(finalizedURL(entry.url))
        }
    }

    private static func metadata(at url: URL) throws -> Metadata {
        try withSegment(url) { _, index in index.metadata }
    }

    private static func withSegment<T>(_ url: URL, committedCount: Int? = nil,
                                       _ action: (UnsafeRawBufferPointer, Index) throws -> T) throws -> T {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= Recording.maxFileSize else { throw RecordingError.tooLarge }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        let recovering = url.deletingPathExtension().pathExtension == "partial"
        return try bytes.withUnsafeBytes { mapped in
            try action(mapped, index(mapped, recovering: recovering && committedCount == nil, committedCount: committedCount))
        }
    }

    static func shiftedTicks(_ start: Int64, by time: Double) throws -> Int64 {
        let offset = (time * Double(Recording.ticksPerSecond)).rounded()
        guard let exactOffset = Int64(exactly: offset), (0...(Recording.maxTicks - start)).contains(exactOffset)
        else { throw RecordingError.invalid }
        return start + exactOffset
    }

    private static func reading(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> Reading {
        func double(_ field: Int) -> Double {
            Double(bitPattern: buffer.loadUnaligned(fromByteOffset: offset + field, as: UInt64.self).littleEndian)
        }
        return Reading(time: double(0), voltage: double(8), current: double(16))
    }

}
