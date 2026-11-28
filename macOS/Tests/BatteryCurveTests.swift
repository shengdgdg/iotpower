import Foundation

struct BatteryCurveTests {
    static func run() throws {
        let points = BatteryCurve.defaultVoltages
        let curve = try BatteryCurve(millivolts: points, capacity: 2, unit: .ampHours)
        let expected = Data([
            0x55, 0xaa, 0x40, 0x0c,
            0x68, 0x10, 0, 0, 0xf0, 0x0f, 0, 0, 0xa0, 0x0f, 0, 0, 0x5a, 0x0f, 0, 0,
            0x1e, 0x0f, 0, 0, 0xec, 0x0e, 0, 0, 0xce, 0x0e, 0, 0, 0xba, 0x0e, 0, 0,
            0x92, 0x0e, 0, 0, 0x60, 0x0e, 0, 0, 0xc4, 0x09, 0, 0,
            1, 0x50, 0xa9, 0xab, 0x4c, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x0a, 0x0d
        ])
        precondition(curve.frame == expected && expected.count == 64)
        let energy = try BatteryCurve(millivolts: points, capacity: 2, unit: .wattHours)
        precondition(energy.frame[48] == 0 && energy.frame.prefix(48) == expected.prefix(48))
        for malformed in [points.dropLast().map { $0 }, [-1] + points.dropFirst(), [5001] + points.dropFirst()] {
            do {
                _ = try BatteryCurve(millivolts: malformed, capacity: 1, unit: .wattHours)
                preconditionFailure("invalid voltage list accepted")
            } catch BatteryCurveError.invalidVoltages { }
        }
        for invalid: Float in [0, -.infinity, .nan, .greatestFiniteMagnitude] {
            do {
                _ = try BatteryCurve(millivolts: points, capacity: invalid, unit: .wattHours)
                preconditionFailure("invalid capacity accepted")
            } catch BatteryCurveError.invalidCapacity { }
        }

        var decoder = DeviceProtocol()
        decoder.expectedModel = 2
        let unrelated = frame([9, 2] + [UInt8](repeating: 0, count: 56))
        let otherModel = frame([12, 5] + [UInt8](repeating: 0, count: 56))
        let malformed = frame([12, 2, 0])
        _ = decoder.receive((unrelated + otherModel + malformed)[...])
        precondition(decoder.batteryReplyRevision == 0)
        let acknowledgment = frame([12, 2] + [UInt8](repeating: 0, count: 56))
        _ = decoder.receive(acknowledgment.prefix(40))
        precondition(decoder.batteryReplyRevision == 0)
        _ = decoder.receive(acknowledgment.dropFirst(40))
        precondition(decoder.batteryReplyRevision == 1)

        let capture = CaptureControl()
        let id = capture.beginBatteryChange(curve)!
        let now = ProcessInfo.processInfo.systemUptime
        capture.receiveBatteryReply(now: now)
        precondition(capture.batteryChangeResult(id) == nil)
        precondition(capture.beginOutputChange(model: .pro, draft: InstrumentOutputDraft(current: 1, voltage: 3.3, enabled: true)) == nil)
        precondition(capture.nextBatteryFrame(now: now)?.1 == expected)
        precondition(capture.nextBatteryFrame(now: now + 0.1) == nil)
        capture.receiveBatteryReply(now: now + 0.2)
        guard case .success? = capture.batteryChangeResult(id) else { preconditionFailure("matching reply ignored") }
        let second = capture.beginBatteryChange(curve)!
        _ = capture.nextBatteryFrame(now: now + 3)
        guard case .failure(.timeout)? = capture.batteryChangeResult(second) else { preconditionFailure("timeout not recorded") }
        let disconnect = capture.beginBatteryChange(curve)!
        _ = capture.finishCapture()
        guard case .failure(.disconnected)? = capture.batteryChangeResult(disconnect) else { preconditionFailure("disconnect not recorded") }
        print("PASS: battery curve wire layout, Ah/Wh, Pro reply framing, single write, interlock, timeout and disconnect")
    }
}
