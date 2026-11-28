import Foundation

struct LuaInstrumentSession {
    let model: OutputModel
    let capture: CaptureControl

    func handle(_ request: LuaRequest, isCancelled: @escaping () -> Bool) async -> String? {
        guard !isCancelled() else { return nil }
        if request.operation == "getPower" { return String(capture.scriptMeasurements.energy) }
        guard capture.isActive else { return nil }
        switch request.operation {
        case "getDevice":
            let before = capture.requestOutputStatus()
            return await waitForReply(until: ContinuousClock.now + .seconds(2), isCancelled: isCancelled) {
                let reply = capture.outputStatusReply
                guard reply.revision != before, let status = reply.value,
                      model != .cc || status.pps?.supported == true else { return nil }
                return Self.encode(status.state)
            }
        case "getCV":
            let before = capture.scriptMeasurements.revision
            return await waitForReply(until: ContinuousClock.now + .seconds(1), isCancelled: isCancelled) {
                let reply = capture.scriptMeasurements
                guard reply.revision != before, let block = reply.block else { return nil }
                return "\(block.current),\(block.voltage)"
            }
        case "setDevice":
            guard let current = Double(request[0]), current.isFinite,
                  let voltage = Double(request[1]), voltage.isFinite,
                  request[2] == "true" || request[2] == "false" else { return nil }
            let draft = InstrumentOutputDraft(current: current, voltage: voltage, enabled: request[2] == "true")
            guard let exchange = capture.beginOutputChange(model: model, draft: draft, isCancelled: isCancelled) else { return nil }
            let result = await waitForReply(until: ContinuousClock.now + .seconds(5.5), isCancelled: isCancelled) {
                capture.outputChangeResult(exchange)
            }
            if case .success(let status)? = result { return Self.encode(status.state) }
            if result == nil {
                let error: OutputCommandError = isCancelled() ? .cancelled : (capture.isActive ? .timeout : .disconnected)
                capture.failOutputChange(exchange, error: error)
            }
            return nil
        case "sendMonitorData":
            guard model == .cc, request.fields.count == 8,
                  let cpu = UInt8(request[0]), cpu != 0xff, let memory = UInt8(request[1]), let gpu = UInt8(request[2]),
                  let year = UInt16(request[3]), let month = UInt8(request[4]), let day = UInt8(request[5]),
                  let hour = UInt8(request[6]), let minute = UInt8(request[7]) else { return nil }
            let frame = DeviceProtocol.monitorReport(cpu: cpu, memory: memory, gpu: gpu, year: year,
                                                     month: month, day: day, hour: hour, minute: minute)
            return await sendCCCommand(frame, minimumFirmware: "1.0.8", isCancelled: isCancelled)
        case "playCCBuzzer":
            guard model == .cc, (1...56).contains(request.fields.count) else { return nil }
            let notes = request.fields.compactMap { UInt8($0) }
            guard notes.count == request.fields.count, let frame = DeviceProtocol.buzzerCommand(notes) else { return nil }
            return await sendCCCommand(frame, minimumFirmware: "1.1.1", isCancelled: isCancelled)
        default:
            return nil
        }
    }

    private func sendCCCommand(_ frame: [UInt8], minimumFirmware: String, isCancelled: @escaping () -> Bool) async -> String? {
        let deadline = ContinuousClock.now + .seconds(3)
        guard let id = capture.queueCCCommand(frame, minimumFirmware: minimumFirmware, deadline: deadline,
                                              isCancelled: isCancelled) else { return nil }
        defer { capture.clearCCCommand(id) }
        let sent = await waitForReply(until: deadline, isCancelled: isCancelled) { capture.ccCommandResult(id) }
        return sent == true ? "sent" : nil
    }

    private func waitForReply<Reply>(until deadline: ContinuousClock.Instant, isCancelled: () -> Bool, read: () -> Reply?) async -> Reply? {
        while capture.isActive, !isCancelled(), !Task.isCancelled, ContinuousClock.now < deadline {
            if let reply = read() { return reply }
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return nil }
        }
        return nil
    }

    static func encode(_ state: OutputState) -> String {
        "\(state.microamps),\(state.millivolts),\(state.enabled ? 1 : 0)"
    }
}
