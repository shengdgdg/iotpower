import Foundation

enum CaptureCache: String, CaseIterable, Identifiable {
    case disk = "磁盘缓存"
    case memory = "内存缓存"

    var id: Self { self }
}

struct CaptureOptions {
    static let defaultSegmentSeconds = 300
    static let segmentSecondsKey = "captureSegmentSeconds"

    let segmentDuration: Double
    var cache: CaptureCache = .disk
    var simplify = false
    var memoryAutoSave = true
    var readFirmwareVersion = true

    var detail: RecordingDetail { simplify ? .blockValues : .raw }

    static func parseSegmentSeconds(_ text: String) -> Int? {
        guard let seconds = Int32(text.trimmingCharacters(in: .whitespaces)), seconds > 0 else { return nil }
        return Int(seconds)
    }

    static func configuredSegmentSeconds(_ stored: Int) -> Int {
        stored > 0 && Int32(exactly: stored) != nil ? stored : defaultSegmentSeconds
    }
}

struct CaptureResult {
    let recording: Recording?
    let droppedFrames: UInt64
    let issue: String?
    var totals: BlockTotals? = nil
    var generation: UInt64 = 0
    var firmwareVersion: String? = nil
    var errorCode: String? = nil
    var sampleCount: Int = 0
    var stopReason: CaptureStopReason? = nil
    var outputShutdown: InstrumentOutputShutdown? = nil
}

struct CaptureUpdate {
    let readings: [Reading]
    let recentBlocks: [Reading]
    let count: Int
    let droppedFrames: UInt64
    let totals: BlockTotals
    let peaks: MeasurementPeaks
    let generation: UInt64
    let historyBounds: ClosedRange<Double>?
    var firmwareVersion: String? = nil
    var stoppingAutomatically = false
    var startTicks: Int64? = nil
}

final class CaptureControl: @unchecked Sendable {
    // One complete compatibility block followed by the next block's starting point.
    static let statisticsLookahead = Recording.blockSize + 1

    private let lock = NSLock()
    private var value: UInt64 = 0
    private weak var collector: CaptureCollector?
    private var rule = CaptureStopRule()
    private var stopReason: CaptureStopReason?
    private var captureEnded = false
    private var statusRequest: UInt64 = 0
    private var statusReply: (value: InstrumentOutputStatus?, revision: UInt64) = (nil, 0)
    private var sampleReply: (block: Reading?, revision: UInt64, energy: Double) = (nil, 0, 0)
    private var outputExchange: InstrumentOutputExchange?
    private var batteryExchange: BatteryCurveExchange?
    private var ccCommand: CCCommandTransfer?

    private struct CCCommandTransfer {
        enum Phase { case queued, sending, completed(Bool) }

        let id = UUID()
        let frame: [UInt8]
        let minimumFirmware: String
        let deadline: ContinuousClock.Instant
        let isCancelled: () -> Bool
        var phase = Phase.queued
    }

    var generation: UInt64 { lock.withLock { value } }
    var automaticStopRequested: Bool { lock.withLock { stopReason != nil } }
    var isActive: Bool { lock.withLock { !captureEnded && stopReason == nil } }

    var outputStatusRequest: UInt64 { lock.withLock { statusRequest } }
    var outputStatusReply: (value: InstrumentOutputStatus?, revision: UInt64) { lock.withLock { statusReply } }

    @discardableResult
    func requestOutputStatus() -> UInt64 {
        lock.withLock {
            statusRequest &+= 1
            return statusReply.revision
        }
    }

    func publishOutputStatus(_ status: InstrumentOutputStatus, revision: UInt64) {
        lock.withLock {
            statusReply = (status, revision)
            outputExchange?.receive(status, now: ProcessInfo.processInfo.systemUptime)
        }
    }

    func beginOutputChange(model: OutputModel, draft: InstrumentOutputDraft, isCancelled: @escaping () -> Bool = { false }) -> UUID? {
        lock.withLock {
            guard !captureEnded, stopReason == nil, !isCancelled(),
                  batteryExchange == nil || batteryExchange?.result != nil,
                  outputExchange == nil || outputExchange?.result != nil else { return nil }
            let exchange = InstrumentOutputExchange(model: model, draft: draft, now: ProcessInfo.processInfo.systemUptime,
                                                    isCancelled: isCancelled)
            outputExchange = exchange
            return exchange.id
        }
    }

    func nextOutputAction(model: OutputModel?, now: Double) -> (id: UUID, action: InstrumentOutputExchange.Action)? {
        lock.withLock {
            guard let id = outputExchange?.id, !captureEnded, stopReason == nil else { return nil }
            guard outputExchange?.model == model else {
                outputExchange?.fail(.disconnected)
                return nil
            }
            guard let action = outputExchange?.nextAction(now: now) else { return nil }
            return (id, action)
        }
    }

    func outputChangeResult(_ id: UUID) -> Result<InstrumentOutputStatus, OutputCommandError>? {
        lock.withLock { outputExchange?.id == id ? outputExchange?.result : nil }
    }

    func failOutputChange(_ id: UUID, error: OutputCommandError) {
        lock.withLock {
            if outputExchange?.id == id { outputExchange?.fail(error) }
        }
    }

    func beginBatteryChange(_ curve: BatteryCurve) -> UUID? {
        lock.withLock {
            guard !captureEnded, stopReason == nil, outputExchange == nil || outputExchange?.result != nil,
                  batteryExchange == nil || batteryExchange?.result != nil else { return nil }
            let exchange = BatteryCurveExchange(curve: curve, now: ProcessInfo.processInfo.systemUptime)
            batteryExchange = exchange
            return exchange.id
        }
    }

    func nextBatteryFrame(now: Double) -> (UUID, Data)? {
        lock.withLock {
            guard !captureEnded, stopReason == nil, let id = batteryExchange?.id,
                  let frame = batteryExchange?.nextFrame(now: now) else { return nil }
            return (id, frame)
        }
    }

    func receiveBatteryReply(now: Double) {
        lock.withLock { batteryExchange?.receive(now: now) }
    }

    func batteryChangeResult(_ id: UUID) -> Result<Void, BatteryCurveError>? {
        lock.withLock { batteryExchange?.id == id ? batteryExchange?.result : nil }
    }

    func failBatteryChange(_ id: UUID, error: BatteryCurveError) {
        lock.withLock { if batteryExchange?.id == id { batteryExchange?.fail(error) } }
    }

    func queueCCCommand(_ frame: [UInt8], minimumFirmware: String, deadline: ContinuousClock.Instant,
                        isCancelled: @escaping () -> Bool) -> UUID? {
        lock.withLock {
            guard !captureEnded, stopReason == nil, ccCommand == nil, !isCancelled() else { return nil }
            let transfer = CCCommandTransfer(frame: frame, minimumFirmware: minimumFirmware, deadline: deadline,
                                             isCancelled: isCancelled)
            ccCommand = transfer
            return transfer.id
        }
    }

    func sendCCCommand(firmwareVersion: String?, send: ([UInt8]) throws -> Void) {
        let queued = lock.withLock { () -> CCCommandTransfer? in
            guard !captureEnded, stopReason == nil, let transfer = ccCommand, case .queued = transfer.phase else { return nil }
            guard ContinuousClock.now < transfer.deadline, !transfer.isCancelled() else {
                ccCommand?.phase = .completed(false)
                return nil
            }
            switch FirmwareVersionStatus.compare(firmwareVersion, to: transfer.minimumFirmware) {
            case .matching, .newer:
                ccCommand?.phase = .sending
                return transfer
            case .unread:
                return nil
            default:
                ccCommand?.phase = .completed(false)
                return nil
            }
        }
        guard let queued else { return }
        let sent: Bool
        if isActive, !Task.isCancelled, !queued.isCancelled(), ContinuousClock.now < queued.deadline {
            sent = (try? send(queued.frame)) != nil
        } else {
            sent = false
        }
        lock.withLock {
            if ccCommand?.id == queued.id { ccCommand?.phase = .completed(sent) }
        }
    }

    func ccCommandResult(_ id: UUID) -> Bool? {
        lock.withLock {
            guard let transfer = ccCommand, transfer.id == id, case .completed(let sent) = transfer.phase else { return nil }
            return sent
        }
    }

    func clearCCCommand(_ id: UUID) {
        lock.withLock {
            if ccCommand?.id == id { ccCommand = nil }
        }
    }

    var scriptMeasurements: (block: Reading?, revision: UInt64, energy: Double) { lock.withLock { sampleReply } }

    fileprivate func publishSampleBlock(_ block: Reading, energy: Double, generation: UInt64) {
        lock.withLock {
            guard value == generation else { return }
            sampleReply = (block, sampleReply.revision &+ 1, energy)
        }
    }

    func clear() {
        lock.withLock {
            value &+= 1
            sampleReply.block = nil
            sampleReply.energy = 0
        }
    }

    func apply(_ rule: CaptureStopRule) {
        lock.withLock { self.rule = rule }
    }

    func stopForTimer() -> Bool {
        lock.withLock {
            guard !captureEnded, stopReason == nil, rule.seconds != nil else { return false }
            stopReason = .timer
            outputExchange?.fail(.automaticStop)
            batteryExchange?.fail(.disconnected)
            return true
        }
    }

    func waitForTimer(seconds: Double) async -> Bool {
        do {
            try await Task.sleep(for: .seconds(seconds))
            return !Task.isCancelled && stopForTimer()
        } catch {
            return false
        }
    }

    fileprivate func stopForSamples(_ samples: [Reading]) -> Bool {
        lock.withLock {
            if stopReason == nil, let reason = rule.triggered(by: samples) {
                stopReason = reason
                outputExchange?.fail(.automaticStop)
                batteryExchange?.fail(.disconnected)
            }
            return stopReason != nil
        }
    }

    func finishCapture() -> CaptureStopReason? {
        lock.withLock {
            captureEnded = true
            outputExchange?.fail(.disconnected)
            batteryExchange?.fail(.disconnected)
            return stopReason
        }
    }

    fileprivate func attach(_ collector: CaptureCollector) {
        lock.withLock { self.collector = collector }
    }

    func readHistory(_ range: ClosedRange<Double>, generation: UInt64, extendThrough: Double? = nil) throws -> Recording {
        let source = lock.withLock { value == generation ? collector : nil }
        guard let source else { throw CancellationError() }
        let recording = try source.readHistory(range, generation: generation, extendThrough: extendThrough)
        guard self.generation == generation else { throw CancellationError() }
        return recording
    }
}

final class CaptureCollector {
    private let name: String
    private let model: OutputModel?
    private let options: CaptureOptions
    private let directory: URL?
    private let control: CaptureControl
    private let started = Date()
    // Protects the storage and time origin while the capture loop publishes new samples.
    private let historyLock = NSLock()
    private var timeOffset = 0.0
    private var generation: UInt64 = 0
    private var transportDropped: UInt64 = 0
    private var droppedAtReset: UInt64 = 0
    private var journal: CaptureJournal?
    private var memory: [Reading] = []
    private var blocks = SampleBlocks()
    private var totals = BlockTotals()
    private var peaks = MeasurementPeaks()
    private var recentBlocks: [Reading] = []
    private var nextUpdate = 0.0
    private var preview: [Reading] = []
    private var firstStoredTime: Double?
    private var historyClosed = false
    private(set) var count = 0
    private(set) var hasReceivedSamples = false
    private(set) var firmwareVersion: String?
    private var lastInputTime = -Double.infinity
    private var writeFailed = false

    init(name: String, model: OutputModel? = nil, options: CaptureOptions, directory: URL? = nil,
         control: CaptureControl = CaptureControl()) throws {
        self.name = name
        self.model = model
        self.options = options
        self.directory = directory
        self.control = control
        if options.cache == .disk { journal = try makeJournal() }
        control.attach(self)
    }

    func noteFirmwareVersion(_ version: String) {
        historyLock.withLock {
            guard firmwareVersion == nil else { return }
            firmwareVersion = version
            journal?.noteFirmwareVersion(version)
        }
    }

    private var instrument: Recording.Instrument? {
        model.map { Recording.Instrument(model: $0, firmwareVersion: firmwareVersion) }
    }

    @discardableResult
    func append(_ samples: [Reading], dropped: UInt64,
                onUpdate: @MainActor (CaptureUpdate) -> Void) async throws -> Bool {
        guard let first = samples.first, let last = samples.last else { return false }
        var previous = lastInputTime
        for sample in samples {
            guard sample.isValid, sample.time >= previous else { throw RecordingError.invalid }
            previous = sample.time
        }
        lastInputTime = previous
        writeFailed = true
        try clearIfRequested(startingAt: first.time)
        let rebased = timeOffset == 0 ? samples : samples.map {
            Reading(time: $0.time - timeOffset, voltage: $0.voltage, current: $0.current)
        }
        let averaged = blocks.append(rebased[...])
        let stored = options.simplify ? averaged : rebased
        try retain(stored)
        let shouldStop = !Task.isCancelled && control.stopForSamples(samples)
        writeFailed = false
        transportDropped = dropped
        hasReceivedSamples = true
        count += samples.count
        if firstStoredTime == nil { firstStoredTime = stored.first?.time }
        for reading in stored { peaks.append(reading) }
        preview.append(contentsOf: stored)
        let minimumTime = last.time - timeOffset - 2
        let expired = preview.prefix { $0.time < minimumTime }.count
        if expired > 0 { preview.removeFirst(expired) }
        for block in averaged { totals.append(block) }
        if let block = averaged.last { control.publishSampleBlock(block, energy: totals.energy, generation: generation) }
        recentBlocks.append(contentsOf: averaged)
        let expiredBlocks = recentBlocks.prefix { $0.time < last.time - timeOffset - 60 }.count
        if expiredBlocks > 0 { recentBlocks.removeFirst(expiredBlocks) }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextUpdate || shouldStop {
            let bounds = firstStoredTime.flatMap { start in preview.last.map { start...$0.time } }
            await onUpdate(CaptureUpdate(readings: preview, recentBlocks: recentBlocks, count: count,
                                         droppedFrames: dropped - min(dropped, droppedAtReset),
                                         totals: totals, peaks: peaks, generation: generation, historyBounds: bounds,
                                         firmwareVersion: firmwareVersion, stoppingAutomatically: shouldStop,
                                         startTicks: try? CaptureJournal.shiftedTicks(Recording.wallClockTicks(started), by: timeOffset)))
            nextUpdate = now + 0.12
        }
        return shouldStop
    }

    func shutDownOutput(statusRequest: Data, send: (Data) throws -> Void,
                        receive: () throws -> InstrumentOutputShutdown.Reply?,
                        now: () -> Double = { ProcessInfo.processInfo.systemUptime }) -> InstrumentOutputShutdown? {
        guard let model, model.supportsAutomaticOutputShutdown else { return nil }
        return InstrumentOutputShutdown.run(model: model, latest: control.outputStatusReply.value,
                                            statusRequest: statusRequest, send: send, receive: receive, now: now)
    }

    func finish(dropped: UInt64, error: Error?, shutDownOutput: (() -> InstrumentOutputShutdown?)? = nil) -> CaptureResult {
        let stopReason = control.finishCapture()
        let outputShutdown = stopReason.flatMap { _ in shutDownOutput?() }
        var failure = (!Task.isCancelled || writeFailed) ? error : nil
        if !writeFailed {
            do {
                try clearIfRequested(startingAt: max(0, lastInputTime))
                if let tail = blocks.finish() {
                    if options.simplify { try retain([tail]) }
                    totals.append(tail)
                }
                if options.cache == .disk { try historyLock.withLock { try journal?.finish() } }
            } catch {
                if failure == nil { failure = error }
            }
        }
        var recording: Recording?
        do {
            var (samples, latestURL) = historyLock.withLock {
                historyClosed = true
                let buffered = memory
                memory = []
                return (buffered, journal?.latestURL)
            }
            if let first = samples.first {
                let origin = first.time
                let ticks = try CaptureJournal.shiftedTicks(Recording.wallClockTicks(started), by: origin + timeOffset)
                for index in samples.indices {
                    let reading = samples[index]
                    samples[index] = Reading(time: reading.time - origin, voltage: reading.voltage, current: reading.current)
                }
                recording = Recording(name: name, readings: samples, startTicks: ticks, detail: options.detail)
            } else if let url = latestURL {
                recording = try Recording.load(url)
            }
        } catch {
            if failure == nil { failure = error }
        }
        recording?.instrument = instrument
        return CaptureResult(recording: recording, droppedFrames: dropped - min(dropped, droppedAtReset),
                             issue: failure?.localizedDescription, totals: count > 0 ? totals : nil, generation: generation,
                             firmwareVersion: firmwareVersion, errorCode: failure.map(CaptureDiagnostics.code), sampleCount: count,
                             stopReason: stopReason, outputShutdown: outputShutdown)
    }

    private func makeJournal() throws -> CaptureJournal {
        let target = try directory ?? CaptureJournal.historyDirectory()
        return try CaptureJournal(name: name, started: started.addingTimeInterval(timeOffset), segmentDuration: options.segmentDuration,
                                  directory: target, detail: options.detail, model: model, firmwareVersion: firmwareVersion)
    }

    private func clearIfRequested(startingAt time: Double) throws {
        let requested = control.generation
        guard requested != generation else { return }
        try historyLock.withLock {
            if options.cache == .disk {
                if options.simplify, let tail = blocks.finish() { try retainLocked([tail]) }
                try journal?.finish()
            }
            generation = requested
            timeOffset = time
            journal = options.cache == .disk ? try makeJournal() : nil
            memory.removeAll(keepingCapacity: true)
        }
        preview.removeAll(keepingCapacity: true)
        firstStoredTime = nil
        recentBlocks.removeAll(keepingCapacity: true)
        blocks = SampleBlocks()
        totals = BlockTotals()
        peaks = MeasurementPeaks()
        count = 0
        droppedAtReset = transportDropped
        nextUpdate = 0
    }

    private func retain(_ samples: [Reading]) throws {
        try historyLock.withLock { try retainLocked(samples) }
    }

    private func retainLocked(_ samples: [Reading]) throws {
        guard let first = samples.first else { return }
        if options.cache == .disk {
            guard let journal else { throw RecordingError.invalid }
            try journal.append(samples)
        } else {
            if options.memoryAutoSave, let start = memory.first,
               first.time - start.time >= options.segmentDuration || memory.count + samples.count > Recording.maxReadings {
                try saveMemory()
            }
            guard memory.count + samples.count <= Recording.maxReadings else { throw RecordingError.tooLarge }
            guard samples.allSatisfy(\.isValid) else { throw RecordingError.invalid }
            memory.append(contentsOf: samples)
        }
    }

    private func saveMemory() throws {
        if journal == nil { journal = try makeJournal() }
        guard let journal else { throw RecordingError.invalid }
        for offset in stride(from: 0, to: memory.count, by: 8192) {
            try journal.append(Array(memory[offset..<min(memory.count, offset + 8192)]))
        }
        try journal.finish()
        memory.removeAll(keepingCapacity: true)
    }

    fileprivate func readHistory(_ range: ClosedRange<Double>, generation: UInt64,
                                 extendThrough: Double?) throws -> Recording {
        let limit = 110_000
        let lookahead = CaptureControl.statisticsLookahead
        let followingRange = extendThrough.flatMap { $0 > range.upperBound ? range.upperBound.nextUp...$0 : nil }
        let (disk, retained, retainedTail, offset, instrument) = try historyLock.withLock {
            guard !historyClosed, generation == self.generation else { throw CancellationError() }
            let selected = memory.readings(in: range)
            guard selected.count <= limit else { throw RecordingError.tooLarge }
            let tail = followingRange.map { Array(memory.readings(in: $0).prefix(lookahead)) } ?? []
            return (journal?.snapshot, Array(selected), tail, timeOffset, self.instrument)
        }
        func merge(_ stored: inout [Reading], with retained: [Reading]) {
            // If a failed disk flush retained RAM, prefer the complete RAM copy of that part.
            if let first = retained.first, let duplicate = stored.firstIndex(where: { $0.time >= first.time }) {
                stored.removeSubrange(duplicate...)
            }
            stored.append(contentsOf: retained)
        }
        var samples = try disk?.readings(in: range, limit: limit - retained.count) ?? []
        merge(&samples, with: retained)
        if let followingRange {
            var tail = try disk?.readings(in: followingRange, limit: lookahead, prefix: true) ?? []
            merge(&tail, with: retainedTail)
            samples.append(contentsOf: tail.prefix(lookahead))
        }
        let ticks = try CaptureJournal.shiftedTicks(Recording.wallClockTicks(started), by: offset)
        return Recording(name: name, readings: samples, startTicks: ticks, detail: options.detail, instrument: instrument)
    }

}
