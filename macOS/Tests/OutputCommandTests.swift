import Foundation

struct OutputCommandTests {
    static func run() throws {
        var polling = InstrumentStatusPoll()
        precondition(!polling.shouldSend(generation: 0, now: 1))
        precondition(polling.shouldSend(generation: 1, now: 1))
        precondition(!polling.shouldSend(generation: 1, now: 1.1))
        precondition(polling.shouldSend(generation: 1, now: 1.5))
        precondition(polling.shouldSend(generation: 1, now: 2))
        precondition(!polling.shouldSend(generation: 1, now: 3))
        precondition(polling.shouldSend(generation: 2, now: 3))
        polling.didReceive()
        precondition(!polling.shouldSend(generation: 2, now: 4))
        try exchanges()
        try ccPPSStepsAndDisable()

        let pro = try OutputCommand(model: .pro, current: 123.4567, voltage: 4.5678, enabled: true, pps: nil)
        precondition(pro.bytes == usb([1, 0, 0, 0, 0xd7, 0x11, 0, 0, 0x40, 0xe2, 0x01, 0]))
        precondition(pro.expected == OutputState(microamps: 123_456, millivolts: 4567, enabled: true))

        let plus = try OutputCommand(model: .plus, current: 5000, voltage: 24, enabled: false, pps: nil)
        precondition(plus.bytes == usb([0, 0, 0, 0, 0xc0, 0x5d, 0, 0, 0x40, 0x4b, 0x4c, 0]))

        let cc = try OutputCommand(model: .cc, current: 3000, voltage: 11, enabled: true, pps: .simulated)
        precondition(cc.bytes == usb([1, 0xf8, 0x2a, 0xb8, 0x0b]))

        let low = try OutputCommand(model: .v1, current: 2, voltage: 3.3, enabled: true, pps: nil)
        precondition(low.bytes == Data([0xaa, 0x55, 8, 6, 0x40, 0, 7, 0xd0, 0, 0, 0x0c, 0xe4, 0x0d, 0x0a]))
        let high = try OutputCommand(model: .v1, current: 257.9, voltage: 5, enabled: false, pps: nil)
        precondition(high.bytes == Data([0xaa, 0x55, 8, 6, 0x80, 0, 1, 1, 0, 0, 0x13, 0x88, 0x0d, 0x0a]))

        expect(.setpointOutOfRange) {
            _ = try OutputCommand(model: .pro, current: 1, voltage: 12, enabled: true, pps: nil)
        }
        expect(.setpointOutOfRange) {
            _ = try OutputCommand(model: .cc, current: 1, voltage: 3, enabled: true, pps: .simulated)
        }
        expect(.setpointOutOfRange) {
            _ = try OutputCommand(model: .plus, current: .nan, voltage: 12, enabled: true, pps: nil)
        }
        expect(.ppsUnavailable) {
            _ = try OutputCommand(model: .cc, current: 10, voltage: 5, enabled: true, pps: nil)
        }
        expect(.reservedCurrent) {
            _ = try OutputCommand(model: .v1, current: 3.5, voltage: 5, enabled: true, pps: nil)
        }

        var device = SimulatedOutputDevice(model: .pro, pps: nil)
        let applied = try device.set(current: 123.4567, voltage: 4.5678, enabled: true) { command in
            precondition(command.bytes == pro.bytes)
            return .accepted(OutputState(microamps: 123_456, millivolts: 4567, enabled: true))
        }
        precondition(device.state == applied)
        expect(.rejected) { _ = try device.set(current: 0, voltage: 0, enabled: false) { _ in .rejected } }
        expect(.timeout) { _ = try device.set(current: 0, voltage: 0, enabled: false) { _ in .timeout } }
        expect(.stateMismatch) {
            _ = try device.set(current: 0, voltage: 0, enabled: false) { _ in .accepted(applied) }
        }
        precondition(device.state == applied)
        let off = try device.set(current: 0, voltage: 0, enabled: false)
        precondition(device.state == .off && off == .off)
        print("PASS: Pro, Plus, CC/PPS and V1 output command bytes, limits and simulated readback failures")
    }

    private static func exchanges() throws {
        let draft = InstrumentOutputDraft(current: 250, voltage: 4.2, enabled: true)
        let previous = InstrumentOutputStatus(state: .off)
        let command = try OutputCommand(model: .pro, current: draft.current, voltage: draft.voltage, enabled: draft.enabled, pps: nil)
        let expected = InstrumentOutputStatus(state: command.expected)
        var successful = InstrumentOutputExchange(model: .pro, draft: draft, now: 0)
        successful.receive(expected, now: 0)
        guard case .query? = successful.nextAction(now: 0) else { preconditionFailure("missing preflight query") }
        successful.receive(previous, now: 0.1)
        guard case .write(let bytes)? = successful.nextAction(now: 0.2) else { preconditionFailure("missing output command") }
        precondition(bytes == command.bytes)
        successful.receive(expected, now: 0.25)
        precondition(successful.result == nil && successful.nextAction(now: 0.25) == nil)
        guard case .query? = successful.nextAction(now: 0.4) else { preconditionFailure("missing readback query") }
        successful.receive(previous, now: 0.41)
        precondition(successful.result == nil)
        guard case .query? = successful.nextAction(now: 1) else { preconditionFailure("did not retry readback") }
        successful.receive(expected, now: 1.1)
        let verified = try successful.result!.get()
        precondition(verified == expected)
        precondition(successful.nextAction(now: 1.2) == nil)

        var timedOut = InstrumentOutputExchange(model: .pro, draft: draft, now: 0)
        _ = timedOut.nextAction(now: 0)
        precondition(timedOut.nextAction(now: 2) == nil)
        guard case .failure(.timeout)? = timedOut.result else { preconditionFailure("preflight timeout") }
        timedOut.receive(previous, now: 2.1)
        precondition(timedOut.nextAction(now: 2.2) == nil)

        func afterWrite() -> InstrumentOutputExchange {
            var exchange = InstrumentOutputExchange(model: .pro, draft: draft, now: 0)
            _ = exchange.nextAction(now: 0)
            exchange.receive(previous, now: 0.1)
            _ = exchange.nextAction(now: 0.2)
            return exchange
        }
        var mismatch = afterWrite()
        _ = mismatch.nextAction(now: 0.4)
        mismatch.receive(previous, now: 0.5)
        _ = mismatch.nextAction(now: 2.3)
        guard case .failure(.stateMismatch)? = mismatch.result else { preconditionFailure("expected readback mismatch") }
        var disconnected = afterWrite()
        disconnected.fail(.disconnected)
        guard case .failure(.disconnected)? = disconnected.result else { preconditionFailure("expected disconnect") }

        let limits = InstrumentOutputStatus.PPS(supported: true, millivolts: 3300...11_000, milliamps: 500...3000)
        let pps = InstrumentOutputStatus(state: OutputState(microamps: 500_000, millivolts: 5000, enabled: true), pps: limits)
        var tooLow = InstrumentOutputExchange(model: .cc, draft: draft, now: 0)
        _ = tooLow.nextAction(now: 0)
        tooLow.receive(pps, now: 0.1)
        guard case .failure(.setpointOutOfRange)? = tooLow.result else { preconditionFailure("ignored PPS minimum current") }
        let zeroVoltageOff = InstrumentOutputDraft(current: 500, voltage: 0, enabled: false)
        var voltageBelowMinimum = InstrumentOutputExchange(model: .cc, draft: zeroVoltageOff, now: 0)
        _ = voltageBelowMinimum.nextAction(now: 0)
        voltageBelowMinimum.receive(pps, now: 0.1)
        guard case .failure(.setpointOutOfRange)? = voltageBelowMinimum.result else {
            preconditionFailure("ignored PPS minimum voltage when turning off output")
        }
        precondition(voltageBelowMinimum.nextAction(now: 0.2) == nil)
        print("PASS: output preflight, single write, fresh readback, timeout, disconnect and PPS limits")
    }

    private static func ccPPSStepsAndDisable() throws {
        let capability = InstrumentOutputStatus.PPS(supported: true, millivolts: 3300...11_000, milliamps: 100...3000)
        let startingState = OutputState(microamps: 500_000, millivolts: 3300, enabled: true)
        let startingStatus = InstrumentOutputStatus(state: startingState, pps: capability)
        let appliedState = OutputState(microamps: 1_000_000, millivolts: 4560, enabled: true)
        let appliedStatus = InstrumentOutputStatus(state: appliedState, pps: capability)

        func prepare(_ draft: InstrumentOutputDraft) -> (InstrumentOutputExchange, Data) {
            var exchange = InstrumentOutputExchange(model: .cc, draft: draft, now: 0)
            guard case .query? = exchange.nextAction(now: 0) else { preconditionFailure("missing PPS preflight") }
            exchange.receive(startingStatus, now: 0.1)
            guard case .write(let frame)? = exchange.nextAction(now: 0.2) else { preconditionFailure("missing PPS command") }
            exchange.receive(appliedStatus, now: 0.25)
            precondition(exchange.result == nil)
            guard case .query? = exchange.nextAction(now: 0.4) else { preconditionFailure("missing PPS readback") }
            return (exchange, frame)
        }

        let (settingExchange, settingFrame) = prepare(InstrumentOutputDraft(current: 1049.9, voltage: 4.567, enabled: true))
        var setting = settingExchange
        precondition(settingFrame == usb([1, 0xd7, 0x11, 0x19, 0x04]))
        setting.receive(InstrumentOutputStatus(state: OutputState(microamps: 1_049_000, millivolts: 4567, enabled: true),
                                               pps: capability), now: 0.41)
        precondition(setting.result == nil)
        setting.receive(appliedStatus, now: 0.42)
        let confirmed = try setting.result?.get()
        precondition(confirmed == appliedStatus)

        let (disablingExchange, disablingFrame) = prepare(InstrumentOutputDraft(current: 850, voltage: 5, enabled: false))
        var disabling = disablingExchange
        precondition(disablingFrame == usb([0, 0x88, 0x13, 0x52, 0x03]))
        disabling.receive(appliedStatus, now: 0.41)
        precondition(disabling.result == nil)
        let offState = OutputState(microamps: 1_000_000, millivolts: 4560, enabled: false)
        let offStatus = InstrumentOutputStatus(state: offState, pps: capability)
        disabling.receive(offStatus, now: 0.42)
        let disabled = try disabling.result?.get()
        precondition(disabled == offStatus)

        var simulated = SimulatedOutputDevice(model: .cc, pps: .simulated)
        let simulatedApplied = try simulated.set(current: 1049.9, voltage: 4.567, enabled: true)
        let simulatedDisabled = try simulated.set(current: 850, voltage: 5, enabled: false)
        precondition(simulatedApplied == appliedState && simulatedDisabled == offState)

        expect(.setpointOutOfRange) {
            let limits = PPSOutputLimits(millivolts: 3301...11_000, maximumMilliamps: 3000)
            _ = try OutputCommand(model: .cc, current: 500, voltage: 3.301, enabled: true, pps: limits)
        }
        expect(.setpointOutOfRange) {
            let limits = PPSOutputLimits(millivolts: 3300...11_000, maximumMilliamps: 3000, minimumMilliamps: 501)
            _ = try OutputCommand(model: .cc, current: 501, voltage: 3.3, enabled: true, pps: limits)
        }
        print("PASS: CC PPS quantized readback, effective limits and disable retaining the last setpoints")
    }

    private static func usb(_ payload: [UInt8]) -> Data {
        Data([0x55, 0xaa, 0x40, 6] + payload + Array(repeating: 0, count: 58 - payload.count) + [0x0a, 0x0d])
    }

    private static func expect(_ expected: OutputCommandError, operation: () throws -> Void) {
        do {
            try operation()
            preconditionFailure("expected \(expected)")
        } catch {
            precondition(error as? OutputCommandError == expected)
        }
    }
}
