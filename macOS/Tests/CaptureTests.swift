import Foundation

struct CaptureTests {
    static func run(_ root: URL) async throws {
        try await simplifiedDisk(root)
        try await memoryCache(root)
        try await customSegmentInterval(root)
        try await clearDuringCapture(root)
        try await liveHistory(root)
        try await automaticStops(root)
        try await automaticOutputShutdown()
        print("PASS: disk and RAM cache, clear and continue, live history, memory recovery, block averages and export detail")
        try await windowsSelectionRoundTrip(root)
        try await pausedWindowsSelection(root)
    }

    private static func pausedWindowsSelection(_ root: URL) async throws {
        for (cache, autosave) in [(CaptureCache.disk, true), (.memory, true), (.memory, false)] {
            let path = root.appendingPathComponent("paused-statistics-\(cache.rawValue)-\(autosave)", isDirectory: true)
            let control = CaptureControl()
            let options = CaptureOptions(segmentDuration: 1, cache: cache, memoryAutoSave: autosave)
            let collector = try CaptureCollector(name: "Paused statistics", options: options, directory: path, control: control)
            for (index, start) in [0.0, 0.008, 1, 4, 4.008, 5].enumerated() {
                let packet = (0..<80).map { point in
                    Reading(time: start + Double(point) * Recording.sampleInterval,
                            voltage: 4, current: Double(1 + index * 100 + point))
                }
                try await collector.append(packet, dropped: 0) { _ in }
            }

            let selection = 0...1.0012
            let pauseEnd = 4 + 2 * Recording.sampleInterval
            let ordinary = try control.readHistory(selection, generation: 0)
            precondition(WindowsSelectionAnalysis(ordinary, range: selection) == nil)
            let contextual = try control.readHistory(selection, generation: 0, extendThrough: pauseEnd)
            precondition(contextual.readings.last?.time == pauseEnd)
            precondition(contextual.readings.readings(in: selection).map(\.current) == ordinary.readings.map(\.current))
            let snapshot = try control.readHistory(0...pauseEnd, generation: 0)
            guard let actual = WindowsSelectionAnalysis(contextual, range: selection),
                  let expected = WindowsSelectionAnalysis(snapshot, range: selection) else {
                preconditionFailure("missing Windows statistics across the paused history boundary")
            }
            precondition(actual.count == 161 && actual.duration == 1.0375)
            precondition(actual.count == expected.count && actual.duration == expected.duration)
            precondition(actual.charge == expected.charge && actual.energy == expected.energy && actual.averagePower == expected.averagePower)

            let bounded = try control.readHistory(selection, generation: 0, extendThrough: 5.0079)
            precondition(bounded.readings.count == ordinary.readings.count + CaptureControl.statisticsLookahead)
            precondition(bounded.readings.last?.time == 4 + 13 * Recording.sampleInterval)
            let result = collector.finish(dropped: 0, error: nil)
            precondition(result.issue == nil)
        }
        print("PASS: paused selection fetches bounded Windows statistics context across segments and gaps")
    }

    private static func windowsSelectionRoundTrip(_ root: URL) async throws {
        let blockStarts = [40.0, 40.008, 40.024, 40.032]
        let incoming = blockStarts.enumerated().flatMap { index, start in
            (0..<80).map { point in
                Reading(time: start + Double(point) * Recording.sampleInterval,
                        voltage: 4 + Double(index), current: Double(point + 1) + Double(index) * 100)
            }
        }
        for cache in [CaptureCache.disk, .memory] {
            for simplified in [false, true] {
                let path = root.appendingPathComponent("windows-analysis-\(cache.rawValue)-\(simplified)", isDirectory: true)
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
                let control = CaptureControl()
                let options = CaptureOptions(segmentDuration: 300, cache: cache, simplify: simplified, memoryAutoSave: false)
                let collector = try CaptureCollector(name: "Windows analysis", options: options, directory: path, control: control)
                try await collector.append(incoming, dropped: 1) { _ in }

                let range = simplified ? 0.004...0.028 : 0.005...0.0104
                let history = try control.readHistory(40...40.04, generation: 0)
                precondition(history.readings.first?.time == 40 && history.windowsBlocks == nil)
                let shifted = (40 + range.lowerBound)...(40 + range.upperBound)
                guard let live = WindowsSelectionAnalysis(history, range: shifted) else {
                    preconditionFailure("Windows statistics for live history")
                }

                let result = collector.finish(dropped: 1, error: nil)
                guard let local = result.recording, result.issue == nil,
                      let localAnalysis = WindowsSelectionAnalysis(local, range: range) else {
                    preconditionFailure("Windows statistics for local capture")
                }
                precondition(local.windowsBlocks == nil && local.readings.first?.time == 0)
                let exported = path.appendingPathComponent("capture.iotpl")
                try local.writeIOTPL(to: exported)
                let reopened = try Recording.load(exported)
                guard let roundTrip = WindowsSelectionAnalysis(reopened, range: range) else {
                    preconditionFailure("Windows statistics after export")
                }
                precondition(roundTrip.count == (simplified ? 3 : 43) && roundTrip.usesBlockMeans == simplified)
                for analysis in [live, localAnalysis] {
                    precondition(analysis.count == roundTrip.count && analysis.duration == roundTrip.duration)
                    precondition(analysis.current.minimum == roundTrip.current.minimum && analysis.current.maximum == roundTrip.current.maximum)
                    precondition(analysis.voltage.minimum == roundTrip.voltage.minimum && analysis.voltage.maximum == roundTrip.voltage.maximum)
                    precondition(analysis.currentAverage == roundTrip.currentAverage && analysis.voltageAverage == roundTrip.voltageAverage)
                    precondition(analysis.averagePower == roundTrip.averagePower && analysis.charge == roundTrip.charge && analysis.energy == roundTrip.energy)
                }
            }
        }
        print("PASS: local capture and nonzero history share Windows statistics with exported original and simplified recordings")
    }

    private static func automaticOutputShutdown() async throws {
        let saved = InstrumentOutputStatus(state: OutputState(microamps: 1001, millivolts: 1001, enabled: true))
        let off = InstrumentOutputStatus(state: OutputState(microamps: 1001, millivolts: 1001, enabled: false))
        for model in [OutputModel.v1, .pro, .plus] {
            let control = CaptureControl()
            control.apply(CaptureStopRule(seconds: 1, current: 0...5))
            control.publishOutputStatus(saved, revision: 1)
            let draft = InstrumentOutputDraft(current: 2, voltage: 3.3, enabled: true)
            guard let pending = control.beginOutputChange(model: model, draft: draft) else {
                preconditionFailure("missing in-flight manual change")
            }
            let collector = try CaptureCollector(name: model.rawValue, model: model,
                                                  options: CaptureOptions(segmentDuration: 30, cache: .memory), control: control)
            if model == .v1 {
                precondition(control.stopForTimer())
            } else {
                let triggered = try await collector.append([Reading(time: 0, voltage: 4, current: 6)], dropped: 0) { _ in }
                precondition(triggered)
            }
            guard case .failure(.automaticStop)? = control.outputChangeResult(pending) else {
                preconditionFailure("manual change survived automatic stop")
            }
            precondition(control.nextOutputAction(model: model, now: 1) == nil)
            let query = Data(model == .v1 ? SerialDecoder.statusRequest : DeviceProtocol.statusRequest())
            var time = 0.0
            var sent: [Data] = []
            let completed = collector.finish(dropped: 0, error: nil) {
                collector.shutDownOutput(statusRequest: query, send: { sent.append($0) }, receive: {
                    time += 0.16
                    if sent.count == 1 { return .status(off) } // A queued pre-query reply cannot confirm shutdown.
                    if sent.count == 2 {
                        return .status(model == .v1 ? InstrumentOutputStatus(state: off.state, charging: true) : saved)
                    }
                    return sent.count == 4 ? .status(off) : nil
                }, now: { time })
            }
            precondition(completed.outputShutdown == .confirmed && completed.issue == nil)
            precondition(completed.stopReason == (model == .v1 ? .timer : .aboveLimit(measured: 6, limit: 5)))
            precondition(completed.sampleCount == (model == .v1 ? 0 : 1))
            precondition(sent.count == 4 && sent[1] == query && sent[3] == query && sent[0] == sent[2])
            if model == .v1 {
                precondition(sent[0] == Data([0xaa, 0x55, 8, 6, 0, 0, 3, 0xe9, 0, 0, 3, 0xe9, 0x0d, 0x0a]))
            } else {
                precondition(Array(sent[0].prefix(16)) == [0x55, 0xaa, 0x40, 6, 0, 0, 0, 0, 0xe9, 3, 0, 0, 0xe9, 3, 0, 0])
            }
        }

        let query = Data(DeviceProtocol.statusRequest())
        for expected in [OutputCommandError.timeout, .stateMismatch, .communication] {
            var time = 0.0
            var sent: [Data] = []
            let shutdown = InstrumentOutputShutdown.run(model: .pro, latest: nil, statusRequest: query, send: {
                sent.append($0)
                if expected == .communication { throw USBError.disconnected }
            }, receive: {
                time += 0.16
                return expected == .stateMismatch ? .status(saved) : nil
            }, now: { time })
            precondition(shutdown == .unconfirmed(expected) && shutdown.warning != nil)
            let zero = try OutputCommand(model: .pro, current: 0, voltage: 0, enabled: false, pps: nil)
            let repeated = expected == .timeout || expected == .stateMismatch
            precondition(sent == (repeated ? [zero.bytes, query, zero.bytes, query, zero.bytes, query] : [zero.bytes]))
        }

        for model in [OutputModel?.some(.cc), nil] {
            let control = CaptureControl()
            control.apply(CaptureStopRule(seconds: 1))
            precondition(control.stopForTimer())
            let collector = try CaptureCollector(name: "Read-only stop", model: model,
                                                  options: CaptureOptions(segmentDuration: 30, cache: .memory), control: control)
            let finished = collector.finish(dropped: 0, error: nil) {
                collector.shutDownOutput(statusRequest: query, send: { _ in preconditionFailure("unexpected output write") },
                                            receive: { preconditionFailure("unexpected output read") })
            }
            precondition(finished.stopReason == .timer && finished.outputShutdown == nil)
        }
        let manual = try CaptureCollector(name: "Manual stop", model: .pro,
                                          options: CaptureOptions(segmentDuration: 30, cache: .memory))
        let manualResult = manual.finish(dropped: 0, error: nil) { preconditionFailure("manual stop shut down output") }
        precondition(manualResult.stopReason == nil && manualResult.outputShutdown == nil)
        print("PASS: V1, Pro, Plus automatic off, fresh status, retries, charging, unplug and no write on CC, TCP or manual stop")
    }

    private static func automaticStops(_ root: URL) async throws {
        let range = try CaptureStopRule.validated(seconds: nil, lower: " 0 ", upper: "5")
        let ruleWithTimer = try CaptureStopRule.validated(seconds: "1.5", lower: "0", upper: "5")
        precondition(ruleWithTimer.enabled && ruleWithTimer.seconds == 1.5 && ruleWithTimer.current == 0...5)
        for invalid in ["0", "-1", "nan", "inf", "1e30"] {
            do {
                _ = try CaptureStopRule.validated(seconds: invalid, lower: nil, upper: nil)
                preconditionFailure("accepted invalid duration")
            } catch CaptureStopRuleError.invalidDuration {}
        }
        do {
            _ = try CaptureStopRule.validated(seconds: nil, lower: "6", upper: "5")
            preconditionFailure("accepted reversed current range")
        } catch CaptureStopRuleError.invalidRange {}
        precondition(range.triggered(by: [Reading(time: 0, voltage: 4, current: -1)]) == .belowLimit(measured: -1, limit: 0))

        let control = CaptureControl()
        control.apply(range)
        let path = root.appendingPathComponent("automatic-stop", isDirectory: true)
        let options = CaptureOptions(segmentDuration: 30, simplify: true)
        let collector = try CaptureCollector(name: "Automatic stop", options: options, directory: path, control: control)
        let within = try await collector.append([Reading(time: 0, voltage: 4, current: 0),
                                                 Reading(time: 0.0001, voltage: 4, current: 5)], dropped: 0) { _ in }
        precondition(!within)
        let outside = try await collector.append([Reading(time: 0.0002, voltage: 4, current: 6),
                                                  Reading(time: 0.0003, voltage: 4, current: 1)], dropped: 0) { _ in }
        precondition(outside && !control.stopForTimer())
        let completed = collector.finish(dropped: 0, error: nil)
        precondition(completed.issue == nil && completed.stopReason == .aboveLimit(measured: 6, limit: 5))
        precondition(completed.sampleCount == 4 && completed.recording?.readings.count == 1)
        precondition(completed.recording?.readings.first?.current == 3)
        let sessions = try CaptureJournal.history(in: path)
        precondition(sessions.count == 1 && !sessions[0].interrupted)

        let timer = CaptureControl()
        precondition(!timer.stopForTimer())
        timer.apply(ruleWithTimer)
        precondition(timer.stopForTimer() && !timer.stopForTimer() && timer.finishCapture() == .timer)
        let ended = CaptureControl()
        ended.apply(ruleWithTimer)
        precondition(ended.finishCapture() == nil && !ended.stopForTimer())
        print("PASS: automatic stop validation, inclusive current bounds, timer precedence and saved trigger batch")
    }

    private static func simplifiedDisk(_ root: URL) async throws {
        let path = root.appendingPathComponent("simplified", isDirectory: true)
        let options = CaptureOptions(segmentDuration: 300, simplify: true)
        let collector = try CaptureCollector(name: "Simplified", options: options, directory: path)
        let first = (0..<90).map { point in
            Reading(time: Double(point) * Recording.sampleInterval, voltage: 2 + Double(point) / 10,
                    current: Double(point))
        }
        let second = (0..<21).map { point in
            Reading(time: 0.032 + Double(point) * Recording.sampleInterval, voltage: 4, current: 7)
        }
        let input = first + second
        for start in stride(from: 0, to: input.count, by: 13) {
            try await collector.append(Array(input[start..<min(input.count, start + 13)]), dropped: 0) { _ in }
        }
        let active = try CaptureJournal.history(in: path)
        precondition(active.count == 1 && active[0].interrupted && active[0].detail == .blockValues)
        precondition(collector.count == 111)
        let result = collector.finish(dropped: 1, error: nil)
        guard let trace = result.recording else { preconditionFailure(result.issue ?? "missing simplified result") }
        precondition(result.issue == nil && result.droppedFrames == 1 && trace.detail == .blockValues)
        precondition(trace.readings.map(\.time) == [0, 0.008, 0.032])
        precondition(abs(trace.readings[0].voltage - 5.95) < 1e-12)
        precondition(abs(trace.readings[0].current - 39.5) < 1e-12)
        precondition(abs(trace.readings[1].current - 84.5) < 1e-12)
        precondition(abs(trace.readings[2].current - 7) < 1e-12)
        let summary = MeasurementAnalysis(trace.readings[1...], sampleInterval: trace.detail.interval)
        precondition(summary.effectiveDuration == 0 && summary.energy == 0)
        let sessions = try CaptureJournal.history(in: path)
        let selection = try sessions[0].read(0.007...0.032)
        precondition(selection.detail == .blockValues && selection.readings.count == 2)

        let iotpl = root.appendingPathComponent("简化.iotpl")
        let csv = root.appendingPathComponent("简化逐点.csv")
        let windowsCSV = root.appendingPathComponent("简化块.csv")
        try trace.writeIOTPL(to: iotpl)
        try trace.writeCSV(to: csv)
        try trace.writeWindowsCSV(to: windowsCSV)
        for url in [iotpl, csv, windowsCSV] {
            let reloaded = try Recording.load(url)
            precondition(reloaded.detail == .blockValues && reloaded.readings.map(\.time) == [0, 0.008, 0.032])
            precondition(reloaded.readings.map(\.current) == trace.readings.map(\.current))
        }
    }

    private static func memoryCache(_ root: URL) async throws {
        let path = root.appendingPathComponent("memory", isDirectory: true)
        let options = CaptureOptions(segmentDuration: 1, cache: .memory)
        let collector = try CaptureCollector(name: "Memory", model: .v1, options: options, directory: path)
        try await append(collector, at: 0)
        precondition(!FileManager.default.fileExists(atPath: path.path))
        try await append(collector, at: 1)
        collector.noteFirmwareVersion("2.1.4")
        try await append(collector, at: 2)
        let sessions = try CaptureJournal.history(in: path)
        precondition(sessions.count == 1 && sessions[0].segments.count == 2 && !sessions[0].interrupted)
        let saved = try sessions[0].read(0...2)
        precondition(saved.readings.map(\.time) == [0, 1])
        precondition(saved.instrument == Recording.Instrument(model: .v1, firmwareVersion: "2.1.4"))
        let result = collector.finish(dropped: 0, error: nil)
        precondition(result.issue == nil && result.recording?.readings.map(\.current) == [2])
        precondition(result.recording?.startTicks == saved.startTicks.map { $0 + 20_000_000 })
        precondition(result.recording?.instrument == saved.instrument)
        let afterStop = try CaptureJournal.history(in: path)
        precondition(afterStop[0].segments.count == 2)

        let memoryOnly = root.appendingPathComponent("memory-only", isDirectory: true)
        let isolated = CaptureOptions(segmentDuration: 1, cache: .memory, memoryAutoSave: false)
        let scratch = try CaptureCollector(name: "No auto-save", options: isolated, directory: memoryOnly)
        try await append(scratch, at: 0)
        try await append(scratch, at: 4)
        let retained = scratch.finish(dropped: 0, error: nil)
        precondition(retained.recording?.readings.map(\.time) == [0, 4])
        precondition(!FileManager.default.fileExists(atPath: memoryOnly.path))

        let blocked = root.appendingPathComponent("not-a-directory")
        try Data([1]).write(to: blocked)
        let recoverable = try CaptureCollector(name: "Recoverable", options: options, directory: blocked)
        try await append(recoverable, at: 0)
        do {
            try await append(recoverable, at: 2)
            preconditionFailure("expected auto-save to fail")
        } catch {
            let recovered = recoverable.finish(dropped: 0, error: error)
            precondition(recovered.issue != nil && recovered.recording?.readings.map(\.current) == [0])
        }
    }

    private static func append(_ collector: CaptureCollector, at time: Double) async throws {
        try await collector.append([Reading(time: time, voltage: 4, current: time)], dropped: 0) { _ in }
    }

    private static func customSegmentInterval(_ root: URL) async throws {
        precondition(CaptureOptions.parseSegmentSeconds(" 75 ") == 75)
        for invalid in ["", "0", "-1", "1.5", "5m", "2147483648"] {
            precondition(CaptureOptions.parseSegmentSeconds(invalid) == nil)
        }
        for previous in [60, 300, 900] {
            precondition(CaptureOptions.configuredSegmentSeconds(previous) == previous)
        }
        precondition(CaptureOptions.configuredSegmentSeconds(0) == 300)
        precondition(CaptureOptions.configuredSegmentSeconds(Int.max) == 300)

        let seconds = CaptureOptions.configuredSegmentSeconds(75)
        for cache in CaptureCache.allCases {
            let path = root.appendingPathComponent("custom-" + cache.rawValue, isDirectory: true)
            let options = CaptureOptions(segmentDuration: Double(seconds), cache: cache)
            let collector = try CaptureCollector(name: "Custom interval", options: options, directory: path)
            try await append(collector, at: 0)
            try await append(collector, at: 74.5)
            try await append(collector, at: 75)
            try await append(collector, at: 149.5)
            try await append(collector, at: 150)
            let result = collector.finish(dropped: 0, error: nil)
            precondition(result.issue == nil && result.sampleCount == 5)
            let sessions = try CaptureJournal.history(in: path)
            precondition(sessions.count == 1)
            let bounds = sessions[0].segments.compactMap { $0.metadata?.bounds }
            let expected: [ClosedRange<Double>] = [0...74.5, 75...149.5]
            precondition(bounds == (cache == .disk ? expected + [150...150] : expected))
            precondition(result.recording?.readings.map(\.current) == [150])
        }
        print("PASS: custom 75-second disk and memory segmentation, legacy preferences and invalid input")
    }

    private static func clearDuringCapture(_ root: URL) async throws {
        let path = root.appendingPathComponent("capture-clear", isDirectory: true)
        let control = CaptureControl()
        let options = CaptureOptions(segmentDuration: 300)
        let collector = try CaptureCollector(name: "Continue", model: .plus, options: options, directory: path, control: control)
        func block(at time: Double, current: Double) -> [Reading] {
            (0..<80).map { Reading(time: time + Double($0) * 0.0001, voltage: 4, current: current) }
        }
        try await collector.append(block(at: 0, current: 1000), dropped: 14) { update in
            precondition(update.generation == 0 && update.count == 80 && update.peaks[.current]?.current == 1000)
        }
        control.clear()
        collector.noteFirmwareVersion("1.1.2")
        try await collector.append(block(at: 1, current: 2), dropped: 15) { update in
            precondition(update.generation == 1 && update.count == 80 && update.droppedFrames == 1)
            precondition(update.readings.first?.time == 0 && update.totals.energy == 0)
            precondition(update.peaks[.current]?.current == 2)
        }
        try await collector.append(block(at: 1.016, current: 3), dropped: 16) { _ in }
        let result = collector.finish(dropped: 16, error: nil)
        precondition(result.recording?.instrument == Recording.Instrument(model: .plus, firmwareVersion: "1.1.2"))
        precondition(result.generation == 1 && result.droppedFrames == 2 && result.recording?.readings.count == 160)
        precondition(abs((result.totals?.energy ?? 0) * 3600 - 12 * 0.016) < 1e-12)
        let sessions = try CaptureJournal.history(in: path)
        precondition(sessions.count == 2 && sessions.allSatisfy { $0.segments.count == 1 && !$0.interrupted })
        let firstSamples = try sessions.map { try Recording.load($0.segments[0].url).readings.first?.current }
        precondition(firstSamples.contains(1000) && firstSamples.contains(2))
    }

    private static func liveHistory(_ root: URL) async throws {
        for (cache, autosave) in [(CaptureCache.disk, true), (.memory, true), (.memory, false)] {
            let directory = root.appendingPathComponent("live-\(cache.rawValue)-\(autosave)")
            let control = CaptureControl()
            let options = CaptureOptions(segmentDuration: 1, cache: cache, memoryAutoSave: autosave)
            let collector = try CaptureCollector(name: "Live", options: options, directory: directory, control: control)
            try await append(collector, at: 0)
            try await append(collector, at: 0.5)
            try await append(collector, at: 4)
            let read = try control.readHistory(0.5...4, generation: 0)
            precondition(read.readings.map(\.time) == [0.5, 4] && read.readings.map(\.current) == [0.5, 4])
            let gap = try control.readHistory(1...3, generation: 0)
            precondition(gap.readings.isEmpty && collector.count == 3)
            control.clear()
            do {
                _ = try control.readHistory(0...1, generation: 0)
                preconditionFailure("read old capture generation")
            } catch is CancellationError {}
            try await append(collector, at: 9)
            let restarted = try control.readHistory(0...4, generation: 1)
            precondition(restarted.readings.map(\.time) == [0] && restarted.readings.map(\.current) == [9])
            let complete = collector.finish(dropped: 0, error: nil)
            precondition(complete.issue == nil && complete.recording?.readings.count == 1)
        }
    }
}
