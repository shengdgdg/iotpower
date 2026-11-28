import Foundation

func frame(_ payload: [UInt8]) -> [UInt8] {
    let length = payload.count + 6
    return [0xaa, 0x55, UInt8(truncatingIfNeeded: length), UInt8(length >> 8)] + payload + [0x0a, 0x0d]
}

func measurement(_ model: UInt8, packet: UInt32, voltageCode: UInt16, currentCode: UInt16) -> [UInt8] {
    var payload = [1, model]
    let pair = [UInt8(truncatingIfNeeded: voltageCode), UInt8(voltageCode >> 8),
                UInt8(truncatingIfNeeded: currentCode), UInt8(currentCode >> 8)]
    for _ in 0..<800 { payload += pair }
    withUnsafeBytes(of: packet.littleEndian) { payload += $0 }
    return frame(payload)
}

func status(_ model: UInt8, command: UInt8, coefficients: [Float]) -> [UInt8] {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = command
    payload[1] = model
    for (index, number) in coefficients.enumerated() {
        let start = 2 + index * 4
        withUnsafeBytes(of: number.bitPattern.littleEndian) { payload.replaceSubrange(start..<(start + 4), with: $0) }
    }
    return frame(payload)
}

func near(_ first: Double, _ second: Double) -> Bool { abs(first - second) < 0.000001 }

struct ProtocolTest {
    static func run() {
        let emptyBody = Array(repeating: UInt8(0), count: 58) + [0x0a, 0x0d]
        precondition(DeviceProtocol.statusRequest() == [0x55, 0xaa, 0x40, 0x04] + emptyBody)
        precondition(DeviceProtocol.statusRequest(plus: true) == [0x55, 0xaa, 0x40, 0x0d] + emptyBody)
        let versionRequest = DeviceProtocol.versionRequest
        precondition(versionRequest.count == 64 && versionRequest.prefix(4) == [0x55, 0xaa, 64, 3])
        precondition(versionRequest.suffix(2) == [0x0a, 0x0d] && versionRequest[4..<62].allSatisfy { $0 == 0 })
        var identity = DeviceProtocol()
        identity.expectedModel = 4
        var version = [UInt8(3), 2] + Array("1.3.2".utf8) + Array(repeating: 0, count: 51)
        _ = identity.receive(frame(version)[...])
        precondition(identity.firmwareVersion == nil)
        version[1] = 4
        let valid = frame(version)
        _ = identity.receive(valid.prefix(9))
        precondition(identity.firmwareVersion == nil)
        _ = identity.receive(valid.dropFirst(9))
        precondition(identity.firmwareVersion == "1.3.2")
        outputStatus()
        let ccStatus = status(4, command: 4, coefficients: [0.00125, 0, 0.1, 4, 0.3, 0, 0.4, 0])
        let sample = measurement(4, packet: UInt32.max, voltageCode: 32, currentCode: 0x4000 | 40)
        var cc = DeviceProtocol()
        precondition(cc.receive(sample[...]).isEmpty)
        let prefix: [UInt8] = [5, 0xaa, 0x55, 0, 0, 15]
        let combined = prefix + ccStatus + sample
        var ccSamples: [Reading] = []
        for index in stride(from: 0, to: combined.count, by: 37) {
            ccSamples += cc.receive(combined[index..<min(index + 37, combined.count)])
        }
        precondition(ccSamples.count == 800 && near(ccSamples[0].voltage, 4) && near(ccSamples[0].current, 0.4))
        precondition(cc.receive(sample[...]).isEmpty)
        let ccWrap = cc.receive(measurement(4, packet: 1, voltageCode: 30, currentCode: 0x4000 | 40)[...])
        precondition(near(ccWrap[0].time, 0.16) && cc.skippedPackets == 1)

        var pro = DeviceProtocol()
        _ = pro.receive(status(2, command: 4, coefficients: [0.03125, 0, 0.1, 4, 0.3, 0, 0.4, 0])[...])
        let proSamples = pro.receive(measurement(2, packet: 1, voltageCode: 32, currentCode: 0x4000 | 40)[...])
        precondition(proSamples.count == 800 && near(proSamples[0].voltage, 4) && near(proSamples[0].current, 0.404))

        var plus = DeviceProtocol()
        _ = plus.receive(status(5, command: 4, coefficients: [])[...])
        precondition(plus.needsPlusCalibration && DeviceProtocol.statusRequest(plus: true)[3] == 13)
        _ = plus.receive(status(5, command: 13, coefficients: [0, 0, 0, 0, 0, 0, 0, 0, 2, 10, 3, 10, 0.1, 2])[...])
        let plusSamples = plus.receive(measurement(5, packet: 1, voltageCode: 0x4000 | 40, currentCode: 60)[...])
        precondition(!plus.needsPlusCalibration && plusSamples.count == 800)
        precondition(near(plusSamples[0].voltage, 6) && near(plusSamples[0].current, 0.11))
        print("PASS: CC, Pro and Plus fixture decoding, framing, calibration, duplicates, counter wrap and packet gaps")
        packetOrder()
        rangeSwitches()
    }

    private static func packetOrder() {
        var decoder = DeviceProtocol()
        decoder.expectedModel = 4
        _ = decoder.receive(status(5, command: 4, coefficients: [])[...])
        let foreign = measurement(5, packet: 123, voltageCode: 32, currentCode: 0x4000)
        precondition(decoder.receive(foreign[...]).isEmpty)
        precondition(!decoder.needsPlusCalibration && !decoder.receivedMeasurementFrame)
        _ = decoder.receive(status(4, command: 4, coefficients: [0.00125, 0, 0.1, 4, 0.3, 0, 0.4, 0])[...])

        func send(_ packet: UInt32) -> [Reading] {
            decoder.receive(measurement(4, packet: packet, voltageCode: 32, currentCode: 0x4028)[...])
        }

        func check(_ packet: UInt32, frameIndex: Int, lost: UInt64) {
            let readings = send(packet)
            precondition(readings.count == 800 && decoder.skippedPackets == lost)
            precondition(near(readings[0].time, Double(frameIndex) * 0.08))
            precondition(near(readings[799].time, Double(frameIndex) * 0.08 + 0.0799))
        }

        check(UInt32.max - 1, frameIndex: 0, lost: 0)
        check(UInt32.max, frameIndex: 1, lost: 0)
        check(0, frameIndex: 2, lost: 0)
        precondition(send(0).isEmpty && send(UInt32.max).isEmpty)
        check(2, frameIndex: 4, lost: 1)
        precondition(send(1).isEmpty && send(1003).isEmpty && decoder.skippedPackets == 1)
        check(3, frameIndex: 5, lost: 1)
        check(1003, frameIndex: 1005, lost: 1000)
        print("PASS: USB ignores foreign, stale and implausible frames, and keeps gaps and counter wraps")
    }

    private static func rangeSwitches() {
        func samples(_ model: UInt8, voltageCodes: [UInt16], currentCodes: [UInt16],
                     coefficients: [Float], command: UInt8) -> [Reading] {
            var decoder = DeviceProtocol()
            decoder.expectedModel = model
            _ = decoder.receive(status(model, command: command, coefficients: coefficients)[...])
            var packet = measurement(model, packet: 1, voltageCode: voltageCodes[0], currentCode: currentCodes[0])
            for (index, codes) in zip(voltageCodes, currentCodes).enumerated() {
                let offset = 6 + 4 * index
                let (voltage, current) = codes
                packet.replaceSubrange(offset..<offset + 4, with: [UInt8(truncatingIfNeeded: voltage), UInt8(voltage >> 8),
                                                                  UInt8(truncatingIfNeeded: current), UInt8(current >> 8)])
            }
            let values = decoder.receive(packet[...])
            precondition(values.count == 800)
            return Array(values.prefix(currentCodes.count))
        }

        let flags: [UInt16] = [0x0fff, 0x7003, 0xbfff, 0xf001, 0x4000]
        let voltages = Array(repeating: UInt16(32), count: flags.count)
        let cc = samples(4, voltageCodes: voltages, currentCodes: flags,
                         coefficients: [0.00125, 0, 0.125, -0.25, 2, 100, 4, 200], command: 4)
        let pro = samples(2, voltageCodes: voltages, currentCodes: flags,
                          coefficients: [0.03125, 0, 0.125, -0.25, 2, 100, 4, 200], command: 4)
        for (values, expected) in [(cc, [0, 0.03325, 819.096, 0.596, -0.00425]),
                                   (pro, [0, 0.03725, 819.1, 0.6, -0.00025])] {
            for (point, current) in zip(values, expected) {
                precondition(near(point.voltage, 4) && near(point.current, current))
            }
        }

        let plusVoltages = (0..<16).map { UInt16(($0 / 4) << 14) | 40 } + [40]
        let plusCurrents = (0..<16).map { UInt16(($0 % 4) << 14) | 0x3001 } + [0]
        let plus = samples(5, voltageCodes: plusVoltages, currentCodes: plusCurrents,
                           coefficients: [1, 2, 2, 4, 3, 6, 4, 8, 5, 10, 6, 12, 0.125, 1], command: 13)
        let expected = [12.287, 24.574, 36.861, 49.148, 61.435, 73.722] + Array(repeating: 0, count: 10) + [-0.002]
        for (point, current) in zip(plus, expected) {
            precondition(near(point.voltage, 6) && near(point.current, current))
        }
        print("PASS: CC and Pro ranges and signed offsets, plus all 16 Plus range encodings")
    }

    private static func outputStatus() {
        let request = DeviceProtocol.ppsRequest
        precondition(request == [0x55, 0xaa, 64, 8] + Array(repeating: 0, count: 58) + [0x0a, 0x0d])
        for model: UInt8 in [2, 5] {
            var payload: [UInt8] = [4, model]
            payload += Array(repeating: 0, count: 32)
            for field: UInt32 in [1, 12_345, 4_567_890] {
                withUnsafeBytes(of: field.littleEndian) { payload += $0 }
            }
            payload += Array(repeating: 0, count: 12)
            var decoder = DeviceProtocol()
            decoder.expectedModel = model
            _ = decoder.receive(frame(Array(payload.prefix(39)))[...])
            precondition(decoder.outputStatus == nil)
            let bytes = frame(payload)
            _ = decoder.receive(bytes.prefix(41))
            precondition(decoder.outputStatus == nil)
            _ = decoder.receive(bytes.dropFirst(41))
            precondition(decoder.outputStatus?.state == OutputState(microamps: 4_567_890, millivolts: 12_345, enabled: true))
            payload[34] = 2
            _ = decoder.receive(frame(payload)[...])
            precondition(decoder.outputStatusRevision == 1)
            payload[0] = 9
            _ = decoder.receive(frame(payload)[...])
            precondition(decoder.batteryReplyRevision == 0)
        }
        var pps: [UInt8] = [8, 4, 1, 1]
        for field: UInt16 in [9000, 1200, 3300, 11_000, 100, 3000] {
            withUnsafeBytes(of: field.littleEndian) { pps += $0 }
        }
        var cc = DeviceProtocol()
        cc.expectedModel = 4
        _ = cc.receive(frame(pps)[...])
        precondition(cc.outputStatus?.state == OutputState(microamps: 1_200_000, millivolts: 9000, enabled: true))
        precondition(cc.outputStatus?.pps == InstrumentOutputStatus.PPS(supported: true, millivolts: 3300...11_000, milliamps: 100...3000))
        pps[1] = 5
        _ = cc.receive(frame(pps)[...])
        precondition(cc.outputStatusRevision == 1)
        pps[1] = 4
        pps[3] = 0
        _ = cc.receive(frame(pps)[...])
        precondition(cc.outputStatus?.pps == InstrumentOutputStatus.PPS(supported: false, millivolts: nil, milliamps: nil))
        pps[3] = 1
        let firmwareReply = frame(pps + Array(repeating: 0, count: 42))
        _ = cc.receive(firmwareReply.prefix(27))
        precondition(cc.outputStatusRevision == 2)
        _ = cc.receive(firmwareReply.dropFirst(27))
        precondition(cc.outputStatusRevision == 3 && cc.outputStatus?.pps?.millivolts == 3300...11_000)
        print("PASS: Pro and Plus 32-bit output status, fragmented replies, and CC PPS request and capability range")
    }
}
