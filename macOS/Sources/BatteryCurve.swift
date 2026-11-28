import Foundation

struct BatteryCurve: Equatable {
    enum Unit: String, CaseIterable, Codable {
        case wattHours = "Wh"
        case ampHours = "Ah"
    }

    static let defaultVoltages = [4200, 4080, 4000, 3930, 3870, 3820, 3790, 3770, 3730, 3680, 2500]
    let millivolts: [Int]
    let capacity: Float
    let unit: Unit

    init(millivolts: [Int], capacity: Float, unit: Unit) throws {
        guard millivolts.count == Self.defaultVoltages.count, millivolts.allSatisfy({ (0...5000).contains($0) }) else {
            throw BatteryCurveError.invalidVoltages
        }
        guard capacity > 0, (capacity * 45_000_000).isFinite else { throw BatteryCurveError.invalidCapacity }
        self.millivolts = millivolts
        self.capacity = capacity
        self.unit = unit
    }

    var frame: Data {
        var data = Data([0x55, 0xaa, 0x40, 0x0c])
        for voltage in millivolts { data.appendLE(UInt32(voltage)) }
        data.append(unit == .ampHours ? 1 : 0)
        data.appendLE((capacity * 45_000_000).bitPattern)
        data.append(Data(repeating: 0, count: 62 - data.count))
        data.append(contentsOf: [0x0a, 0x0d])
        return data
    }
}

enum BatteryCurveError: LocalizedError {
    case invalidVoltages, invalidCapacity, busy, timeout, disconnected, communication

    var errorDescription: String? {
        switch self {
        case .invalidVoltages: return tr("请输入 11 个 0 至 5000 mV 的整数电压。")
        case .invalidCapacity: return tr("请输入可编码的正容量。")
        case .busy: return tr("仪表正在处理另一条设置，请稍后再试。")
        case .timeout: return tr("未收到电池曲线应答，仪表设置需核对。")
        case .disconnected: return tr("采集已结束，电池曲线设置需核对。")
        case .communication: return tr("电池曲线指令未完整发送。")
        }
    }
}

struct BatteryCurveExchange {
    let id = UUID()
    let curve: BatteryCurve
    let deadline: Double
    private(set) var result: Result<Void, BatteryCurveError>?
    private var sent = false

    init(curve: BatteryCurve, now: Double) {
        self.curve = curve
        deadline = now + 2
    }

    mutating func nextFrame(now: Double) -> Data? {
        guard result == nil else { return nil }
        guard now < deadline else { fail(.timeout); return nil }
        guard !sent else { return nil }
        sent = true
        return curve.frame
    }

    mutating func receive(now: Double) {
        guard sent, result == nil else { return }
        result = now < deadline ? .success(()) : .failure(.timeout)
    }

    mutating func fail(_ error: BatteryCurveError) {
        if result == nil { result = .failure(error) }
    }
}
