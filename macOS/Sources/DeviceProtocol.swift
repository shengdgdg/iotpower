import Foundation

func decodeFirmwareVersion(_ bytes: ArraySlice<UInt8>) -> String? {
    let index = bytes.startIndex
    let digit = UInt8(48)...UInt8(57)
    guard bytes.count == 5,
          digit.contains(bytes[index]), bytes[index + 1] == 46,
          digit.contains(bytes[index + 2]), bytes[index + 3] == 46,
          digit.contains(bytes[index + 4]) else { return nil }
    return String(decoding: bytes, as: UTF8.self)
}

struct DeviceProtocol {
    static let readingsPerFrame = 800
    private static let dataPayloadSize = 2 + 4 * readingsPerFrame + 4
    private static let maximumPacketAdvance: UInt32 = 1_000

    private var buffer: [UInt8] = []
    private var calibration: [UInt8: [Double]] = [:]
    private var lastPacket: UInt32?
    private var frameIndex: UInt64 = 0
    private(set) var skippedPackets: UInt64 = 0
    private(set) var needsPlusCalibration = false
    private(set) var receivedMeasurementFrame = false
    private(set) var firmwareVersion: String?
    private(set) var outputStatus: InstrumentOutputStatus?
    private(set) var outputStatusRevision: UInt64 = 0
    private(set) var batteryReplyRevision: UInt64 = 0
    var expectedModel: UInt8? = nil

    static var versionRequest: [UInt8] {
        readRequest(3)
    }

    static var firmwareUpdateRequest: [UInt8] { readRequest(5) }

    static var ppsRequest: [UInt8] {
        readRequest(8)
    }

    static func monitorReport(cpu: UInt8, memory: UInt8, gpu: UInt8, year: UInt16,
                              month: UInt8, day: UInt8, hour: UInt8, minute: UInt8) -> [UInt8] {
        var frame = readRequest(0xf0)
        frame.replaceSubrange(4..<13, with: [cpu, memory, gpu, UInt8(truncatingIfNeeded: year), UInt8(year >> 8),
                                             month, day, hour, minute])
        return frame
    }

    static func buzzerCommand(_ notes: [UInt8]) -> [UInt8]? {
        // CC treats the first zero byte as the end of the sequence.
        guard (1...56).contains(notes.count), notes.allSatisfy({ $0 >= 8 && $0 & 7 != 0 }) else { return nil }
        var frame = readRequest(0xf0)
        frame[4] = 0xff
        frame.replaceSubrange(5..<(5 + notes.count), with: notes)
        return frame
    }

    private static func readRequest(_ command: UInt8) -> [UInt8] {
        var request = [UInt8](repeating: 0, count: 64)
        request.replaceSubrange(0..<4, with: [0x55, 0xaa, 0x40, command])
        request[62] = 0x0a
        request[63] = 0x0d
        return request
    }

    static func statusRequest(plus: Bool = false) -> [UInt8] {
        readRequest(plus ? 0x0d : 0x04)
    }

    mutating func receive(_ bytes: ArraySlice<UInt8>) -> [Reading] {
        buffer.append(contentsOf: bytes)
        var output: [Reading] = []
        var cursor = 0
        while cursor + 4 <= buffer.count {
            guard buffer[cursor] == 0xaa, buffer[cursor + 1] == 0x55 else {
                cursor += 1
                continue
            }

            let length = Int(buffer[cursor + 2]) | Int(buffer[cursor + 3]) << 8
            guard (7...8192).contains(length) else {
                cursor += 2
                continue
            }
            let end = cursor + length
            guard end <= buffer.count else { break }
            guard buffer[end - 2] == 0x0a, buffer[end - 1] == 0x0d else {
                cursor += 2
                continue
            }
            output.append(contentsOf: decode(buffer[(cursor + 4)..<(end - 2)]))
            cursor = end
        }
        buffer.removeFirst(cursor)
        return output
    }

    private mutating func decode(_ payload: ArraySlice<UInt8>) -> [Reading] {
        guard payload.count >= 2 else { return [] }
        let start = payload.startIndex
        let model = payload[start + 1]
        guard expectedModel == nil || model == expectedModel else { return [] }

        func u16(_ offset: Int) -> UInt16 {
            UInt16(payload[start + offset]) | UInt16(payload[start + offset + 1]) << 8
        }

        func u32(_ offset: Int) -> UInt32 {
            UInt32(u16(offset)) | UInt32(u16(offset + 2)) << 16
        }

        func coefficients(at offset: Int, count: Int) -> [Double] {
            (0..<count).map { Double(Float(bitPattern: u32(offset + 4 * $0))) }
        }

        switch (payload[start], model) {
        case (4, 2), (4, 5):
            if payload.count == 58 {
                let power = u32(34)
                if power <= 1 {
                    noteOutput(InstrumentOutputStatus(state: OutputState(microamps: u32(42), millivolts: u32(38), enabled: power == 1)))
                }
            }
        case (8, 4) where payload.count == 16 || payload.count == 58:
            let enabled = payload[start + 2]
            let supported = payload[start + 3]
            if enabled <= 1, supported <= 1 {
                let minimumVoltage = u16(8), maximumVoltage = u16(10)
                let minimumCurrent = u16(12), maximumCurrent = u16(14)
                let pps = InstrumentOutputStatus.PPS(supported: supported == 1,
                    millivolts: supported == 1 && minimumVoltage <= maximumVoltage ? minimumVoltage...maximumVoltage : nil,
                    milliamps: supported == 1 && minimumCurrent <= maximumCurrent ? minimumCurrent...maximumCurrent : nil)
                noteOutput(InstrumentOutputStatus(state: OutputState(microamps: UInt32(u16(6)) * 1000,
                    millivolts: UInt32(u16(4)), enabled: enabled == 1), pps: pps))
            }
        case (12, 2) where payload.count == 58:
            batteryReplyRevision &+= 1
        default: break
        }

        switch payload[start] {
        case 3 where payload.count == 58 && [2, 4, 5].contains(model):
            if let version = decodeFirmwareVersion(payload[(start + 2)..<(start + 7)]) {
                firmwareVersion = version
            }
            return []
        case 4 where model == 2 || model == 4:
            guard payload.count >= 34 else { return [] }
            let values = coefficients(at: 2, count: 8)
            if values.allSatisfy(\.isFinite), values[0] != 0 { calibration[model] = values }
            return []
        case 4 where model == 5:
            needsPlusCalibration = calibration[model] == nil
            return []
        case 13 where model == 5:
            guard payload.count == 58 else { return [] }
            let values = coefficients(at: 2, count: 14)
            if values.allSatisfy(\.isFinite), values[12] != 0 {
                calibration[model] = values
                needsPlusCalibration = false
            }
            return []
        case 1 where payload.count == Self.dataPayloadSize:
            receivedMeasurementFrame = true
            guard let values = calibration[model] else { return [] }

            let packet = u32(2 + 4 * Self.readingsPerFrame)
            if let lastPacket {
                let distance = packet &- lastPacket
                // The Windows receiver rejects jumps beyond 1,000 packets. Unsigned subtraction also allows a genuine wrap.
                guard (1...Self.maximumPacketAdvance).contains(distance) else { return [] }
                frameIndex += UInt64(distance)
                skippedPackets += UInt64(distance - 1)
            }
            lastPacket = packet
            let time = Double(frameIndex) * Double(Self.readingsPerFrame) * Recording.sampleInterval

            return (0..<Self.readingsPerFrame).map { index in
                let voltageCode = u16(2 + index * 4)
                let currentCode = u16(4 + index * 4)
                let voltage: Double
                let microamps: Double
                if model == 5 {
                    voltage = Double(voltageCode & 0x3fff) * values[12] + values[13]
                    let range = Int(currentCode >> 14) + Int(voltageCode >> 14) * 4
                    microamps = range < 6 ? Double(currentCode & 0x3fff) * values[range * 2] - values[range * 2 + 1] : 0
                } else {
                    voltage = Double(voltageCode) * values[0] * (model == 4 ? 100 : 4) + values[1]
                    let range = Int(currentCode >> 14)
                    let input = Double(currentCode & 0x0fff) * values[range * 2] * 100
                    microamps = range == 0 ? 0 : input - (model == 4 ? voltage : 0) + values[range * 2 + 1]
                }
                return Reading(time: time + Double(index) * Recording.sampleInterval,
                               voltage: voltage, current: microamps / 1000)
            }
        default:
            return []
        }
    }

    private mutating func noteOutput(_ status: InstrumentOutputStatus) {
        outputStatus = status
        outputStatusRevision &+= 1
    }
}
