import Foundation

struct AnalysisTests {
    static func run(_ root: URL) throws {
        let values = [0.0, 0.0001, 0.0002, 1.0, 1.0001, 1.0002].map {
            Reading(time: $0, voltage: 5, current: 200)
        }
        let analysis = MeasurementAnalysis(values[...])
        precondition(analysis.count == 6 && analysis.effectiveDuration < analysis.duration)
        precondition(abs(analysis.effectiveDuration - 0.0004) < 1e-12)
        precondition(abs(analysis.charge - 200 * 0.0004 / 3_600) < 1e-12)
        precondition(abs(analysis.energy - 1_000 * 0.0004 / 3_600) < 1e-12)
        precondition(analysis.current.average == 200 && analysis.voltage.maximum == 5)
        precondition(values.readings(in: 0.0001...1).count == 3)

        let step = [
            Reading(time: 0, voltage: 3, current: 1),
            Reading(time: 0.001, voltage: 3, current: 3),
            Reading(time: 0.002, voltage: 3, current: 1),
            Reading(time: 3, voltage: 3, current: 4)
        ]
        let crossings = MeasurementAnalysis.crossings(in: step[...], at: 2)
        precondition(crossings == [0.0005, 0.0015])
        let stepped = MeasurementAnalysis(step[...])
        precondition(abs(stepped.charge - 0.004 / 3_600) < 1e-12)
        precondition(stepped.current.peakTime == 3)
        blockStatistics()
        waveformNavigation()
        roundedSelectionEndpoints()
        print("PASS: waveform navigation, peak retention, axis bounds, Windows block totals, selected integration and gaps")
        try windowsSelection(root)
    }

    private static func windowsSelection(_ root: URL) throws {
        let input = root.appendingPathComponent("selection-blocks.csv")
        let header = "time,Voltage(V),Current(mA),raw voltage data(V),raw current data(mA)\n"
        let raw = header + "2024-11-28T00:00:00.0000000,4,40,3;3;3;3,1;2;3;4\n"
            + "2024-11-28T00:00:00.0080000,4,50,4;4;4;4,5;6;7;8\n"
            + "2024-11-28T00:00:00.0240000,4,60,5;5;5;5,9;10;11;12\n"
        try raw.write(to: input, atomically: true, encoding: .utf8)
        let recording = try Recording.load(input)
        let range = 0.002...0.016
        guard let selected = WindowsSelectionAnalysis(recording, range: range) else {
            preconditionFailure("raw Windows selection")
        }
        precondition(!selected.usesBlockMeans && selected.count == 6 && selected.duration == 0.018)
        precondition(selected.current.minimum == 2 && selected.current.maximum == 7)
        precondition(selected.currentAverage == 4.5 && selected.voltageAverage == 3.5)
        precondition(abs(selected.charge * 3600 - 0.09) < 1e-12)
        precondition(abs(selected.energy * 3600 - 0.342) < 1e-12 && abs(selected.averagePower - 19) < 1e-12)
        precondition(WindowsSelectionAnalysis(recording, range: 0.024...0.025) == nil)
        let native = MeasurementAnalysis(recording.readings.readings(inMeasurementRange: range), sampleInterval: Recording.sampleInterval)
        precondition(native.count == 4 && abs(native.effectiveDuration - 0.0003) < 1e-12)

        let aligned = header + "2024-11-28T00:00:00.0000000,4,10,4;4,-1;2\n"
            + "2024-11-28T00:00:01.0000000,4,20,4;4,3;4\n"
            + "2024-11-28T00:00:02.0000000,4,30,4;4,5;6\n"
            + "2024-11-28T00:00:03.0000000,4,40,4;4,7;8\n"
        try aligned.write(to: input, atomically: true, encoding: .utf8)
        let alignedRecording = try Recording.load(input)
        guard let whole = WindowsSelectionAnalysis(alignedRecording, range: 0...2) else {
            preconditionFailure("aligned Windows selection")
        }
        precondition(whole.usesBlockMeans && whole.count == 3 && whole.duration == 3)
        precondition(whole.current.minimum == -1 && whole.current.maximum == 6 && whole.currentAverage == 20)
        precondition(whole.charge == 60 / 3600.0 && whole.energy == 240 / 3600.0 && whole.averagePower == 80)

        let scalar = header + "2024-11-28T00:00:00.0000000,4,10,4,10\n"
            + "2024-11-28T00:00:00.0080000,3,30,3,30\n"
            + "2024-11-28T00:00:00.0240000,4,20,4,20\n"
        try scalar.write(to: input, atomically: true, encoding: .utf8)
        let scalarRecording = try Recording.load(input)
        guard let blocks = WindowsSelectionAnalysis(scalarRecording, range: 0.001...0.017) else {
            preconditionFailure("single-value Windows selection")
        }
        precondition(blocks.usesBlockMeans && blocks.count == 2 && blocks.duration == 0.024)
        precondition(blocks.currentAverage == 20 && blocks.voltageAverage == 3.5)
        precondition(abs(blocks.charge * 3600 - 0.56) < 1e-12 && abs(blocks.energy * 3600 - 1.76) < 1e-12)
        print("PASS: Windows selection statistics use original block times, point weights and block means")
    }

    private static func roundedSelectionEndpoints() {
        let start = 0.3937
        let end = 1.3937
        let readings = [0.3936, start, end, 1.3938].map { Reading(time: $0, voltage: 4, current: 1) }
        let peak = 0.64 + 37 * Recording.sampleInterval
        let range = (peak - 0.25)...end.nextDown
        precondition(range.lowerBound == start.nextUp)
        precondition(readings.readings(in: range).isEmpty)
        let selected = readings.readings(inMeasurementRange: range)
        precondition(selected.map(\.time) == [start, end])
        let waveform = Waveform(readings, signal: .current, duration: nil, position: 1, range: range)
        precondition(waveform.visible.indices == selected.indices)
    }

    private static func blockStatistics() {
        let blocks = [
            Reading(time: 0, voltage: 5, current: 10),
            Reading(time: 0.008, voltage: 3, current: 30),
            Reading(time: 0.024, voltage: 4, current: 20)
        ]
        let recording = Recording(name: "blocks", readings: blocks, detail: .blockValues)
        let summary = RecordingSummary(recording)
        precondition(abs(summary.totals.charge * 3600 - (30 * 0.008 + 20 * 0.016)) < 1e-12)
        precondition(abs(summary.totals.energy * 3600 - (90 * 0.008 + 80 * 0.016)) < 1e-12)
        precondition(summary.peaks[.current]?.time == 0.008 && summary.peaks[.voltage]?.time == 0)
        let measurement = DisplayMeasurement(latest: blocks.last, blocks: summary.recentBlocks, averageSeconds: 60)
        precondition(measurement?.current == 20 && measurement?.voltage == 4 && measurement?.power == 80)
        let units = [0.5, 11.0, 1500, -1500].map { DisplayQuantity($0, unit: "mA", automatic: true) }
        precondition(units.map(\.unit) == ["µA", "mA", "A", "A"] && units.map(\.value) == [500, 11, 1.5, -1.5])
    }

    private static func waveformNavigation() {
        let readings = (0..<2400).map { index -> Reading in
            let gap = index >= 1200 ? 0.06 : 0.0
            let time = Double(index) * 0.0001 + gap
            let current = index == 401 ? 333.0 : Double((index % 3) - 1)
            return Reading(time: time, voltage: 4, current: current)
        }
        let waveform = Waveform(readings, signal: .current, duration: nil, position: 1, sampleInterval: 0.0001)
        for columns in [1, 760, 1600] {
            var preserved: [Reading] = []
            var starts: [Double] = []
            waveform.forEachTracePoint(columns: columns, positiveOnly: false) { point, start in
                preserved.append(point)
                if start { starts.append(point.time) }
            }
            precondition(preserved.contains { $0.current == 333 })
            precondition(starts == [readings[0].time, readings[1200].time])
            waveform.forEachTracePoint(columns: columns, positiveOnly: true) { point, _ in
                precondition(point.current > 0)
            }
        }
        let adaptive = WaveformAxis.adaptive.bounds(for: waveform, fixed: 0...1, maximum: nil)
        precondition(adaptive.contains(-1) && adaptive.contains(333))
        let maximum = WaveformAxis.maximum.bounds(for: waveform, fixed: 0...1, maximum: 700)
        precondition(maximum.contains(700))
        precondition(WaveformAxis.fixed.bounds(for: waveform, fixed: -2...3, maximum: 700) == -2...3)
        let noPositive = Waveform([Reading(time: 0, voltage: 0, current: -2)], signal: .current, duration: nil, position: 1)
        precondition(WaveformAxis.logarithmic.bounds(for: noPositive, fixed: 0...1, maximum: nil) == -6...0)
        let narrowed = WaveformNavigation.viewport(0...1, within: 0...1, scale: 0.001)
        precondition(abs(narrowed.upperBound - narrowed.lowerBound - 0.001) < 1e-12)
        let panned = WaveformNavigation.viewport(narrowed, within: 0...1, shift: 10_000)
        precondition(panned.upperBound == 1)
        let moved = SelectionEndpoint.end.move(0.01...0.02, by: 0.001, within: 0...1)
        precondition(abs(moved.upperBound - 0.021) < 1e-12)
        let zoomed = WaveformNavigation.zoom(2...6, within: 0...10, around: 3, scale: 0.5)
        precondition(zoomed == 2.5...4.5)
        precondition(WaveformNavigation.zoom(0...2, within: 0...10, around: 0.1, scale: 2) == 0...4)
        precondition(WaveformNavigation.adjustFixedAxis(10...110, steps: 1, scaling: true) == 10...105)
        precondition(WaveformNavigation.adjustFixedAxis(10...110, steps: 1, scaling: false) == 9...109)
        precondition(WaveformNavigation.adjustFixedAxis(0...0.001, steps: 1, scaling: true) == nil)
        let slice = readings[400...450]
        precondition(WaveformNavigation.nearestSampleIndex(to: 0.040_12, in: slice) == 401)
        precondition(WaveformNavigation.nearestSampleIndex(to: 0, in: slice) == slice.startIndex)
        precondition(WaveformNavigation.nearestSampleIndex(to: 1, in: []) == nil)
        let recorded = Recording(name: "Timestamp", readings: readings, startTicks: Recording.unixEpochTicks)
        precondition(recorded.recordedWallClock(at: 401) == "1970-01-01 00:00:00.0401000")
        precondition(recorded.recordedWallClock(at: -1) == nil)
    }
}
