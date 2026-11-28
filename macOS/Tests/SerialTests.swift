import Darwin
import Foundation

struct SerialTests {
    static func run() {
        let registered = SerialPort(path: "/dev/cu.vendor-specific", registryID: 9)
        let samePath = SerialPort(path: "/dev/cu.usbserial-A", registryID: 10)
        let fallback = SerialPort(path: "/dev/cu.SLAB_USBtoUART")
        let listed = SerialPort.available(verified: [registered, samePath], deviceNames: [
            "tty.usbserial-A", "cu.Bluetooth-Incoming-Port", "cu.usbserial-A", "cu.SLAB_USBtoUART"
        ])
        precondition(listed == [fallback, samePath, registered])
        precondition(SerialPort.available(verified: [], deviceNames: ["cu.CP210x-1"]).first?.registryID == nil)
        print("PASS: V1 registry discovery merges and deduplicates known legacy serial names")
        var status = [UInt8](repeating: 0, count: 51)
        status[0] = 4
        status[1] = 1
        status[24] = 1
        status[26] = 4
        status[27] = 197
        let correction = Float(20).bitPattern.bigEndian
        withUnsafeBytes(of: correction) { status.replaceSubrange(35..<39, with: $0) }
        let reading = frame([1, 1, 0] + Array(repeating: [UInt8(0x03), 0xe8, 0x03, 0xe8], count: 16).flatMap { $0 })
        let alternate = frame([1, 2, 0] + Array(repeating: [UInt8(0x03), 0xe8, 0x80, 0xc8], count: 16).flatMap { $0 })

        var decoder = SerialDecoder()
        precondition(decoder.receive(reading[...]).isEmpty && decoder.sawMeasurements)
        let stream = [UInt8(0x00)] + frame(status) + reading + alternate
        var results: [Reading] = []
        for index in stride(from: 0, to: stream.count, by: 13) {
            results += decoder.receive(stream[index..<min(index + 13, stream.count)])
        }
        precondition(decoder.hasStatus && results.count == 32)
        precondition(abs(results[0].voltage - 1.221) < 1e-12)
        precondition(abs(results[0].current - 0.03) < 1e-12)
        precondition(abs(results[16].time - 0.0016) < 1e-12)
        precondition(abs(results[16].current - 0.98468) < 1e-12)
        precondition(decoder.outputStatus?.state == OutputState(microamps: 256, millivolts: 1221, enabled: false))
        status[23] = 1
        status[28] = 2
        _ = decoder.receive(frame(status)[...])
        precondition(decoder.outputStatus?.state == OutputState(microamps: 256_000, millivolts: 1221, enabled: false))
        precondition(decoder.outputStatus?.charging == true && decoder.outputStatusRevision == 2)
        status[23] = 3
        _ = decoder.receive(frame(status)[...])
        precondition(decoder.outputStatusRevision == 2)
        precondition(SerialDecoder.versionRequest == [0xaa, 0x55, 0, 3, 0x0d, 0x0a])
        let malformedVersion = frame([3, 1, 0] + Array("2.x.4".utf8) + [0])
        precondition(decoder.receive(malformedVersion[...]).isEmpty && decoder.firmwareVersion == nil)
        let version = frame([3, 1, 0] + Array("2.1.4".utf8) + [0])
        precondition(decoder.receive(version[..<11]).isEmpty && decoder.firmwareVersion == nil)
        precondition(decoder.receive(version[11...]).isEmpty && decoder.firmwareVersion == "2.1.4")
        print("PASS: V1 serial framing, missing status, big-endian samples, offsets and alternate range encoding")
        print("PASS: V1 serial firmware version request, malformed reply and fragmented reply")
        print("PASS: V1 output status, switched current units and charging")
        calibrationRanges()
        serialWrites()
    }

    private static func serialWrites() {
        let port = SerialPort(path: "test")
        let channel = Pipe()
        let fd = channel.fileHandleForWriting.fileDescriptor
        precondition(fcntl(fd, F_SETFL, O_NONBLOCK) == 0)
        let expected = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0) })
        let verified = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let received = channel.fileHandleForReading.readDataToEndOfFile()
            precondition(received == expected)
            verified.signal()
        }
        try! port.send(expected, to: fd, operation: "test write", timeoutMilliseconds: 3000)
        try! channel.fileHandleForWriting.close()
        precondition(verified.wait(timeout: .now() + 3) == .success)

        let blocked = Pipe()
        let blockedFD = blocked.fileHandleForWriting.fileDescriptor
        precondition(fcntl(blockedFD, F_SETFL, O_NONBLOCK) == 0)
        do {
            try port.send(expected, to: blockedFD, operation: "test write", timeoutMilliseconds: 20)
            preconditionFailure("write with no reader should time out")
        } catch let error as NSError {
            precondition(error.domain == NSPOSIXErrorDomain && error.code == Int(ETIMEDOUT))
        }
        print("PASS: serial writes resume after short writes and time out under backpressure")
    }

    private static func calibrationRanges() {
        var decoder = SerialDecoder()
        var status = [UInt8](repeating: 0, count: 51)
        status[0] = 4
        status[1] = 1
        status[25] = 200
        status[26] = 4
        status[27] = 247  // 1271 mV, exactly 50 mV above the sample.
        status[28] = 1
        for (range, correction) in [Float(20), 30, 40, 50].enumerated() {
            let offset = 35 + range * 4
            withUnsafeBytes(of: correction.bitPattern.bigEndian) { status.replaceSubrange(offset..<offset + 4, with: $0) }
        }
        _ = decoder.receive(frame(status)[...])

        func reading(_ range: UInt8, model: UInt8 = 1, code: UInt16 = 1000) -> Reading {
            let sample = [UInt8(0x03), 0xe8, UInt8(code >> 8), UInt8(truncatingIfNeeded: code)]
            let packet = frame([1, model, range] + Array(repeating: sample, count: 16).flatMap { $0 })
            let values = decoder.receive(packet[...])
            precondition(values.count == 16 && near(values[0].voltage, 1.221))
            return values[0]
        }

        for (range, value) in [0.03, 0.47, 49.96, 499.95].enumerated() {
            precondition(near(reading(UInt8(range)).current, value))
        }
        precondition(reading(0, code: 0).current == 0)
        status[27] += 1
        _ = decoder.receive(frame(status)[...])
        precondition(near(reading(2).current, 50))
        status[25] = 199
        status[28] = 0
        _ = decoder.receive(frame(status)[...])
        precondition(near(reading(2).current, 49.472))
        for (range, value) in [0, 0.049234, 4.9234, 492.34].enumerated() {
            precondition(near(reading(0, model: 2, code: (UInt16(range) << 14) | 1000).current, value))
        }
        print("PASS: V1 range coefficients, 50 mV boundary, current threshold, and negative sample clamp")
    }

    private static func frame(_ payload: [UInt8]) -> [UInt8] {
        [0x55, 0xaa, UInt8(payload.count - 3)] + payload
            + Array(repeating: 0, count: 67 - payload.count) + [0x0d, 0x0a]
    }
}
