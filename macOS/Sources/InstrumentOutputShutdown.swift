import Foundation

enum InstrumentOutputShutdown: Equatable {
    enum Reply {
        case status(InstrumentOutputStatus)
    }

    case confirmed
    case unconfirmed(OutputCommandError)

    var warning: String? {
        guard case .unconfirmed(let error) = self else { return nil }
        return tr("自动停止后未能确认输出关闭。\(error.localizedDescription)")
    }

    var description: String { warning ?? tr("仪表已确认输出关闭") }

    static func run(model: OutputModel, latest: InstrumentOutputStatus?, statusRequest: Data,
                    send: (Data) throws -> Void, receive: () throws -> Reply?,
                    now: () -> Double = { ProcessInfo.processInfo.systemUptime }) -> Self {
        let savedCommand = latest.flatMap { status in
            try? OutputCommand(model: model, current: Double(status.state.microamps) / 1000,
                               voltage: Double(status.state.millivolts) / 1000, enabled: false, pps: nil)
        }
        guard let command = savedCommand ?? (try? OutputCommand(model: model, current: 0, voltage: 0,
                                                                enabled: false, pps: nil)) else {
            return .unconfirmed(.setpointOutOfRange)
        }
        var failure = OutputCommandError.timeout
        do {
            for _ in 0..<3 {
                try send(command.bytes)
                let started = now()
                var requested = false
                while now() - started < 0.65 {
                    if !requested, now() - started >= 0.12 {
                        try send(statusRequest)
                        requested = true
                    }
                    switch try receive() {
                    case .status(let status)? where requested:
                        if !status.state.enabled, !status.charging { return .confirmed }
                        failure = .stateMismatch
                    default:
                        break
                    }
                }
            }
        } catch {
            return .unconfirmed(.communication)
        }
        return .unconfirmed(failure)
    }
}
