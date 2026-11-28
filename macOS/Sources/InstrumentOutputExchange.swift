import Foundation

struct InstrumentOutputDraft {
    let current: Double
    let voltage: Double
    let enabled: Bool
}

struct InstrumentOutputExchange {
    enum Action {
        case query
        case write(Data)
    }

    private enum Phase {
        case preflight
        case readyToWrite(OutputCommand)
        case readback(OutputCommand)
    }

    let id = UUID()
    let model: OutputModel
    let draft: InstrumentOutputDraft
    private let isCancelled: () -> Bool
    private var phase = Phase.preflight
    private var deadline: Double
    private var nextQuery: Double
    private var querySent = false
    private var mismatched = false
    private(set) var result: Result<InstrumentOutputStatus, OutputCommandError>?

    init(model: OutputModel, draft: InstrumentOutputDraft, now: Double, isCancelled: @escaping () -> Bool = { false }) {
        self.model = model
        self.draft = draft
        self.isCancelled = isCancelled
        deadline = now + 2
        nextQuery = now
    }

    mutating func nextAction(now: Double) -> Action? {
        guard result == nil else { return nil }
        guard !isCancelled() else {
            result = .failure(.cancelled)
            return nil
        }
        guard now < deadline else {
            result = .failure(mismatched ? .stateMismatch : .timeout)
            return nil
        }
        switch phase {
        case .readyToWrite(let command):
            phase = .readback(command)
            deadline = now + 2
            nextQuery = now + 0.12
            querySent = false
            return .write(command.bytes)
        case .preflight, .readback:
            guard now >= nextQuery else { return nil }
            nextQuery = now + 0.5
            querySent = true
            return .query
        }
    }

    mutating func receive(_ status: InstrumentOutputStatus, now: Double) {
        guard result == nil, querySent, now < deadline else { return }
        guard !isCancelled() else {
            result = .failure(.cancelled)
            return
        }
        switch phase {
        case .preflight:
            let limits: PPSOutputLimits?
            if model == .cc {
                guard status.state.enabled, let pps = status.pps, pps.supported,
                      let millivolts = pps.millivolts, let milliamps = pps.milliamps else {
                    result = .failure(.ppsUnavailable)
                    return
                }
                let minimumVoltage = Double(millivolts.lowerBound) / 1000
                let maximumVoltage = Double(millivolts.upperBound) / 1000
                guard (minimumVoltage...maximumVoltage).contains(draft.voltage) else {
                    result = .failure(.setpointOutOfRange)
                    return
                }
                limits = PPSOutputLimits(millivolts: millivolts, maximumMilliamps: milliamps.upperBound,
                                         minimumMilliamps: milliamps.lowerBound)
            } else {
                limits = nil
            }
            do {
                let command = try OutputCommand(model: model, current: draft.current, voltage: draft.voltage,
                                                enabled: draft.enabled, pps: limits)
                phase = .readyToWrite(command)
            } catch let error as OutputCommandError {
                result = .failure(error)
            } catch {
                result = .failure(.communication)
            }
        case .readback(let command):
            let validCapability = model != .cc || status.pps.map { $0.supported || !command.expected.enabled } == true
            if command.confirms(status.state), !status.charging, validCapability {
                result = .success(status)
            } else {
                mismatched = true
            }
        case .readyToWrite:
            break
        }
    }

    mutating func fail(_ error: OutputCommandError) {
        if result == nil { result = .failure(error) }
    }
}
