import Foundation

struct SampleBlocks {
    private var pending: [Reading] = []

    mutating func append(_ samples: ArraySlice<Reading>) -> [Reading] {
        var blocks: [Reading] = []
        for sample in samples {
            if let previous = pending.last, sample.time - previous.time > Recording.sampleInterval * 1.5,
               let block = finish() {
                blocks.append(block)
            }
            pending.append(sample)
            if pending.count == Recording.blockSize, let block = finish() { blocks.append(block) }
        }
        return blocks
    }

    mutating func finish() -> Reading? {
        guard let first = pending.first else { return nil }
        let divisor = Double(pending.count)
        let voltage = pending.reduce(0.0) { $0 + $1.voltage / divisor }
        let current = pending.reduce(0.0) { $0 + $1.current / divisor }
        pending.removeAll(keepingCapacity: true)
        return Reading(time: first.time, voltage: voltage, current: current)
    }
}

struct BlockTotals: Equatable {
    private var previousTime: Double?
    private var milliampSeconds = 0.0
    private var milliwattSeconds = 0.0

    var charge: Double { milliampSeconds / 3600 }
    var energy: Double { milliwattSeconds / 3600 }

    mutating func append(_ block: Reading) {
        if let previousTime, block.time > previousTime {
            // Windows uses the later block's mean over the difference between block timestamps.
            let elapsed = block.time - previousTime
            milliampSeconds += block.current * elapsed
            milliwattSeconds += block.power * elapsed
        }
        previousTime = block.time
    }
}

extension Recording {
    func forEachSampleBlock(_ visit: (Reading) throws -> Void) rethrows {
        if let windowsBlocks, let startTicks {
            for block in windowsBlocks { try visit(block.mean(relativeTo: startTicks)) }
        } else if detail == .blockValues {
            try readings.forEach(visit)
        } else {
            var aggregation = SampleBlocks()
            for index in stride(from: 0, to: readings.count, by: 8192) {
                let batch = readings[index..<min(index + 8192, readings.count)]
                try aggregation.append(batch).forEach(visit)
            }
            if let tail = aggregation.finish() { try visit(tail) }
        }
    }
}

struct RecordingSummary {
    let totals: BlockTotals
    let peaks: MeasurementPeaks
    let recentBlocks: [Reading]

    init(_ recording: Recording) {
        var peaks = MeasurementPeaks()
        var totals = BlockTotals()
        var recent: [Reading] = []
        let lowerBound = (recording.readings.last?.time ?? 0) - 60
        func add(_ block: Reading) {
            totals.append(block)
            if block.time >= lowerBound {
                recent.append(block)
                if recent.count > 15_000 { recent.removeFirst(7_500) }
            }
        }
        for reading in recording.readings { peaks.append(reading) }
        recording.forEachSampleBlock(add)
        self.totals = totals
        self.recentBlocks = recent
        self.peaks = peaks
    }
}

struct MeasurementPeaks {
    private var current: Reading?
    private var voltage: Reading?
    private var power: Reading?

    subscript(signal: Signal) -> Reading? {
        switch signal {
        case .current: return current
        case .voltage: return voltage
        case .power: return power
        }
    }

    mutating func append(_ reading: Reading) {
        if reading.current > (current?.current ?? -.infinity) { current = reading }
        if reading.voltage > (voltage?.voltage ?? -.infinity) { voltage = reading }
        if reading.power > (power?.power ?? -.infinity) { power = reading }
    }
}

struct SignalStatistics {
    var minimum = Double.infinity
    var maximum = -Double.infinity
    var peakTime = 0.0
    private var sum = 0.0
    private var count = 0

    var average: Double { count == 0 ? 0 : sum / Double(count) }

    mutating func append(_ value: Double, time: Double) {
        minimum = min(minimum, value)
        if value > maximum {
            maximum = value
            peakTime = time
        }
        sum += value
        count += 1
    }
}

struct MeasurementAnalysis {
    var current = SignalStatistics()
    var voltage = SignalStatistics()
    var power = SignalStatistics()
    let count: Int
    let duration: Double
    let effectiveDuration: Double
    let charge: Double
    let energy: Double
    let maximumContinuousStep: Double

    init(_ readings: ArraySlice<Reading>, sampleInterval: Double? = nil) {
        count = readings.count
        duration = (readings.last?.time ?? 0) - (readings.first?.time ?? 0)
        let maximumStep = Self.continuityLimit(readings, sampleInterval: sampleInterval)
        maximumContinuousStep = maximumStep
        var effectiveTime = 0.0
        var milliampSeconds = 0.0
        var milliwattSeconds = 0.0
        var previous: Reading?

        for reading in readings {
            current.append(reading.current, time: reading.time)
            voltage.append(reading.voltage, time: reading.time)
            power.append(reading.power, time: reading.time)
            if let previous {
                let delta = reading.time - previous.time
                if delta > 0, delta <= maximumStep {
                    effectiveTime += delta
                    milliampSeconds += (previous.current / 2 + reading.current / 2) * delta
                    milliwattSeconds += (previous.power / 2 + reading.power / 2) * delta
                }
            }
            previous = reading
        }

        effectiveDuration = effectiveTime
        charge = milliampSeconds / 3_600
        energy = milliwattSeconds / 3_600
    }

    // Infer a typical sample period for both raw 10 kHz traces and block-only imports.
    // A lower quartile makes long discontinuities less likely to hide missing samples.
    static func continuityLimit(_ readings: ArraySlice<Reading>, sampleInterval: Double? = nil) -> Double {
        if let sampleInterval { return sampleInterval * 1.5 }
        guard readings.count >= 2 else { return 0 }
        let step = max(1, (readings.count - 1) / 1024)
        var intervals: [Double] = []
        var index = readings.startIndex + 1
        while index < readings.endIndex {
            let delta = readings[index].time - readings[index - 1].time
            if delta > 0 { intervals.append(delta) }
            index += step
        }
        intervals.sort()
        guard !intervals.isEmpty else { return 0 }
        return intervals[intervals.count / 4] * 1.5
    }

    static func crossings(in readings: ArraySlice<Reading>, at threshold: Double, sampleInterval: Double? = nil) -> [Double] {
        let maximumStep = continuityLimit(readings, sampleInterval: sampleInterval)
        var result: [Double] = []
        for (left, right) in zip(readings, readings.dropFirst()) {
            let interval = right.time - left.time
            guard interval > 0, interval <= maximumStep else { continue }
            guard (left.current < threshold && right.current >= threshold)
                || (left.current > threshold && right.current <= threshold) else { continue }
            let fraction = (threshold - left.current) / (right.current - left.current)
            result.append(left.time + fraction * interval)
        }
        return result
    }
}

struct WindowsSelectionAnalysis {
    let current: SignalStatistics
    let voltage: SignalStatistics
    let power: SignalStatistics
    let currentAverage: Double
    let voltageAverage: Double
    let averagePower: Double
    let count: Int
    let usesBlockMeans: Bool
    let duration: Double
    let charge: Double
    let energy: Double

    init?(_ recording: Recording, range: ClosedRange<Double>) {
        guard recording.supportsWindowsSelection, range.lowerBound.isFinite, range.upperBound.isFinite,
              let timeline = try? recording.windowsBlockTimeline() else { return nil }
        let blocks = timeline.blocks
        let ticksPerSecond = Double(Recording.ticksPerSecond)
        let lowerTime = timeline.relativeTime(range.lowerBound)
        let upperTime = timeline.relativeTime(range.upperBound)
        guard upperTime > 0 else { return nil }
        let first = timeline.blockIndex(at: lowerTime, upperBound: blocks.count)
        let end = timeline.blockIndex(at: upperTime, upperBound: blocks.count)
        let last = min(end, blocks.count - 2)
        guard first <= last else { return nil }
        let wholeBlocks = blocks[0].rawPointCount == 1 || (upperTime - lowerTime >= 2
            && timeline.startTime(first) == lowerTime && timeline.startTime(end) == upperTime)

        var firstTick: Int64?
        var endTick: Int64?
        var current = SignalStatistics()
        var voltage = SignalStatistics()
        var power = SignalStatistics()
        var currentSum = 0.0
        var voltageSum = 0.0
        var milliampSeconds = 0.0
        var milliwattSeconds = 0.0
        var count = 0

        for index in first...last {
            guard !Task.isCancelled else { return nil }
            let block = blocks[index]
            let nextTick = blocks[index + 1].ticks
            let blockDuration = Double(nextTick - block.ticks) / ticksPerSecond
            let points = block.rawPointCount
            guard points > 0 else {
                if wholeBlocks { return nil }
                continue
            }
            let start = timeline.startTime(index)
            let step = blockDuration / Double(points)
            for offset in 0..<points {
                let time = start + step * Double(offset)
                if !wholeBlocks {
                    if time < lowerTime { continue }
                    let tick = block.ticks + Int64(step * Double(offset) * ticksPerSecond)
                    if time > upperTime {
                        endTick = tick
                        break
                    }
                    if firstTick == nil { firstTick = tick }
                }
                let point = recording.readings[block.firstReadingIndex + offset]
                current.append(point.current, time: time)
                voltage.append(point.voltage, time: time)
                power.append(point.power, time: time)
                if !wholeBlocks {
                    currentSum += point.current
                    voltageSum += point.voltage
                    milliampSeconds += point.current * step
                    milliwattSeconds += point.power * step
                    count += 1
                }
            }
            if wholeBlocks {
                if firstTick == nil { firstTick = block.ticks }
                endTick = nextTick
                currentSum += block.current
                voltageSum += block.voltage
                milliampSeconds += block.current * blockDuration
                milliwattSeconds += block.voltage * block.current * blockDuration
                count += 1
            }
        }

        // The original needs the next sample or block edge to report a covered duration.
        guard let firstTick, let endTick, endTick > firstTick, count > 0 else { return nil }
        self.duration = Double(endTick - firstTick) / ticksPerSecond
        self.count = count
        self.usesBlockMeans = wholeBlocks
        self.current = current
        self.voltage = voltage
        self.power = power
        self.currentAverage = currentSum / Double(count)
        self.voltageAverage = voltageSum / Double(count)
        self.averagePower = milliwattSeconds / duration
        self.charge = milliampSeconds / 3_600
        self.energy = milliwattSeconds / 3_600
    }
}

extension Array where Element == Reading {
    func readings(inMeasurementRange range: ClosedRange<Double>) -> ArraySlice<Reading> {
        // An independently calculated endpoint can round one step inward from the same sample time.
        readings(in: range.lowerBound.nextDown...range.upperBound.nextUp)
    }

    func readings(in range: ClosedRange<Double>) -> ArraySlice<Reading> {
        func insertionIndex(_ time: Double, inclusive: Bool) -> Int {
            var lower = 0
            var upper = count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if self[middle].time < time || (inclusive && self[middle].time == time) {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            return lower
        }
        return self[insertionIndex(range.lowerBound, inclusive: false)..<insertionIndex(range.upperBound, inclusive: true)]
    }
}
