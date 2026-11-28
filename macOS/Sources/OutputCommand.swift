import Foundation

enum OutputModel: String, CaseIterable {
    case pro = "Pro"
    case plus = "Plus"
    case v1 = "V1"
    case cc = "CC"

    var supportsAutomaticOutputShutdown: Bool { self != .cc }
}

struct PPSOutputLimits {
    let millivolts: ClosedRange<UInt16>
    let maximumMilliamps: UInt16
    var minimumMilliamps: UInt16 = 0

    static let simulated = Self(millivolts: 3300...11000, maximumMilliamps: 3000)
}

struct OutputState: Equatable {
    let microamps: UInt32
    let millivolts: UInt32
    let enabled: Bool

    static let off = Self(microamps: 0, millivolts: 0, enabled: false)
}

struct InstrumentOutputStatus: Equatable {
    struct PPS: Equatable {
        let supported: Bool
        let millivolts: ClosedRange<UInt16>?
        let milliamps: ClosedRange<UInt16>?
    }

    let state: OutputState
    var charging = false
    var pps: PPS? = nil
}

struct InstrumentStatusPoll {
    private var generation: UInt64 = 0
    private var remaining = 0
    private var nextAttempt = 0.0

    mutating func shouldSend(generation: UInt64, now: Double) -> Bool {
        if generation != self.generation {
            self.generation = generation
            remaining = 3
            nextAttempt = now
        }
        guard remaining > 0, now >= nextAttempt else { return false }
        remaining -= 1
        nextAttempt = now + 0.5
        return true
    }

    mutating func didReceive() { remaining = 0 }
}

enum OutputCommandError: LocalizedError {
    case setpointOutOfRange, ppsUnavailable, reservedCurrent
    case rejected, timeout, stateMismatch, disconnected, communication, automaticStop, cancelled

    var errorDescription: String? {
        switch self {
        case .setpointOutOfRange: return tr("电压或限流超出了仪表允许的范围。")
        case .ppsUnavailable: return tr("请在仪表端启用 PPS，刷新后核对电压和电流范围。")
        case .reservedCurrent: return tr("该档位的 3 mA 值由 V1 协议保留。")
        case .rejected: return tr("仪表回复拒绝本次输出设置。")
        case .timeout: return tr("等待仪表状态超时。请刷新并核对输出。")
        case .stateMismatch: return tr("读回值与设定不一致，请核对仪表上的输出。")
        case .disconnected: return tr("采集连接已结束，输出结果待核对。")
        case .communication: return tr("通信未完成，请刷新并核对仪表输出。")
        case .automaticStop: return tr("已触发自动停止，本次输出设定已中止。")
        case .cancelled: return tr("已取消等待仪表输出。")
        }
    }
}

struct OutputCommand {
    let bytes: Data
    let expected: OutputState
    private let comparesSetpoints: Bool

    init(model: OutputModel, current: Double, voltage: Double, enabled: Bool, pps: PPSOutputLimits?) throws {
        let currentRange: ClosedRange<Double>
        let voltageRange: ClosedRange<Double>
        switch model {
        case .v1: (currentRange, voltageRange) = (0...2000, 0...5)
        case .pro: (currentRange, voltageRange) = (0...3000, 0...5)
        case .plus: (currentRange, voltageRange) = (0...5000, 0...24)
        case .cc:
            guard let pps else { throw OutputCommandError.ppsUnavailable }
            currentRange = Double(pps.minimumMilliamps)...Double(pps.maximumMilliamps)
            voltageRange = (Double(pps.millivolts.lowerBound) / 1000)...(Double(pps.millivolts.upperBound) / 1000)
        }
        guard currentRange.contains(current),
              voltageRange.contains(voltage) || (!enabled && voltage == 0) else {
            throw OutputCommandError.setpointOutOfRange
        }

        let millivolts = Self.toThousandths(voltage)
        var expectedMillivolts = millivolts
        let power: UInt8 = enabled ? 1 : 0
        let microamps: UInt32
        var frame: Data
        switch model {
        case .v1:
            let lowRange = current <= 2
            let rawCurrent = lowRange ? UInt16(Self.toThousandths(current)) : UInt16(current)
            guard lowRange || rawCurrent != 3 else { throw OutputCommandError.reservedCurrent }
            let flags: UInt8 = (lowRange ? 0 : 0x80) | (power << 6)
            frame = Data([0xaa, 0x55, 0x08, 0x06, flags, 0])
            frame.appendLE(rawCurrent.byteSwapped)
            frame.append(contentsOf: [0, 0])
            frame.appendLE(UInt16(millivolts).byteSwapped)
            frame.append(contentsOf: [0x0d, 0x0a])
            microamps = UInt32(rawCurrent) * (lowRange ? 1 : 1000)
        case .cc, .pro, .plus:
            frame = Data([0x55, 0xaa, 0x40, 0x06, power])
            if model == .cc {
                let milliamps = UInt16(current)
                // CC firmware divides the requested values into whole PPS steps before applying them.
                expectedMillivolts = millivolts - millivolts % 20
                let expectedMilliamps = milliamps - milliamps % 50
                if enabled && (!voltageRange.contains(Double(expectedMillivolts) / 1000)
                    || !currentRange.contains(Double(expectedMilliamps))) {
                    throw OutputCommandError.setpointOutOfRange
                }
                microamps = UInt32(expectedMilliamps) * 1000
                frame.appendLE(UInt16(millivolts))
                frame.appendLE(milliamps)
            } else {
                microamps = Self.toThousandths(current)
                frame.append(contentsOf: [0, 0, 0])
                frame.appendLE(millivolts)
                frame.appendLE(microamps)
            }
            frame.append(Data(repeating: 0, count: 62 - frame.count))
            frame.append(contentsOf: [0x0a, 0x0d])
        }
        bytes = frame
        expected = OutputState(microamps: microamps, millivolts: expectedMillivolts, enabled: enabled)
        comparesSetpoints = model != .cc || enabled
    }

    func confirms(_ state: OutputState) -> Bool {
        if comparesSetpoints { return state == expected }
        return !state.enabled
    }

    private static func toThousandths(_ value: Double) -> UInt32 {
        let scaled = value * 1000
        let nearest = scaled.rounded()
        return UInt32(abs(scaled - nearest) <= scaled.ulp ? nearest : scaled)
    }
}

struct SimulatedOutputDevice {
    let model: OutputModel
    let pps: PPSOutputLimits?
    private(set) var state: OutputState = .off

    enum Reply {
        case accepted(OutputState), rejected, timeout
    }

    mutating func set(current: Double, voltage: Double, enabled: Bool,
                      exchange: ((OutputCommand) -> Reply)? = nil) throws -> OutputState {
        let command = try OutputCommand(model: model, current: current, voltage: voltage, enabled: enabled, pps: pps)
        let fallback = model == .cc && !enabled
            ? OutputState(microamps: state.microamps, millivolts: state.millivolts, enabled: false)
            : command.expected
        switch exchange?(command) ?? .accepted(fallback) {
        case .rejected: throw OutputCommandError.rejected
        case .timeout: throw OutputCommandError.timeout
        case .accepted(let readback):
            guard command.confirms(readback) else { throw OutputCommandError.stateMismatch }
            state = readback
            return readback
        }
    }
}
