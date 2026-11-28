import Darwin
import Foundation

struct SerialPort: Identifiable, Hashable {
    let path: String
    var registryID: UInt64? = nil
    var id: String { path }
    var title: String { URL(fileURLWithPath: path).lastPathComponent }

    static func available() throws -> [SerialPort] {
        let names = try FileManager.default.contentsOfDirectory(atPath: "/dev")
        return available(verified: (try? verifiedAvailable()) ?? [], deviceNames: names)
    }

    static func available(verified: [Self], deviceNames: [String]) -> [Self] {
        var ports = Dictionary(verified.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        for name in deviceNames where ["cu.slab", "cu.usbserial", "cu.cp210"].contains(where: name.lowercased().hasPrefix) {
            let path = "/dev/" + name
            if ports[path] == nil { ports[path] = Self(path: path) }
        }
        return ports.values.sorted { $0.path < $1.path }
    }

    func openDevice() throws -> Int32 {
        if registryID != nil, !(try Self.verifiedAvailable().contains(self)) { throw SerialDiscoveryError.replaced }
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw serialError(tr("打开串口"), errno) }
        return fd
    }

    func capture(options: CaptureOptions, control: CaptureControl = CaptureControl(),
                 onReady: @MainActor () -> Void = {},
                 onUpdate: @MainActor (CaptureUpdate) -> Void) async -> CaptureResult {
        do {
            let fd = try openDevice()
            defer { close(fd) }
            guard iot_configure_serial(fd) == 0 else { throw serialError(tr("配置 921600 波特率"), errno) }

            let collector = try CaptureCollector(name: "IoT Power V1", model: .v1, options: options, control: control)
            await onReady()
            var decoder = SerialDecoder()
            var buffer = [UInt8](repeating: 0, count: 4096)
            var lastResponse = ProcessInfo.processInfo.systemUptime
            var nextRequest = lastResponse
            var nextVersionRequest = lastResponse
            var versionAttempts = 0
            var outputPoll = InstrumentStatusPoll()
            var outputRevision: UInt64 = 0
            var captureError: Error?
            var commandWriteFailed = false

            func sendCommand(_ bytes: some ContiguousBytes, operation: String) throws {
                do { try send(bytes, to: fd, operation: operation) }
                catch {
                    commandWriteFailed = true
                    throw error
                }
            }

            do {
                while !Task.isCancelled, !control.automaticStopRequested {
                    let now = ProcessInfo.processInfo.systemUptime
                    if !decoder.hasStatus, now >= nextRequest {
                        try sendCommand(SerialDecoder.statusRequest, operation: tr("请求设备状态"))
                        nextRequest = now + 0.5
                    }
                    if outputPoll.shouldSend(generation: control.outputStatusRequest, now: now) {
                        try sendCommand(SerialDecoder.statusRequest, operation: tr("请求设备状态"))
                    }
                    if let operation = control.nextOutputAction(model: .v1, now: now), !Task.isCancelled {
                        let request: Data
                        switch operation.action {
                        case .query: request = Data(SerialDecoder.statusRequest)
                        case .write(let bytes): request = bytes
                        }
                        do { try sendCommand(request, operation: tr("应用到仪表")) }
                        catch {
                            control.failOutputChange(operation.id, error: .communication)
                            throw error
                        }
                    }
                    if options.readFirmwareVersion, collector.hasReceivedSamples, decoder.firmwareVersion == nil,
                       versionAttempts < 3, now >= nextVersionRequest {
                        try sendCommand(SerialDecoder.versionRequest, operation: tr("读取设备固件版本"))
                        versionAttempts += 1
                        nextVersionRequest = now + 0.5
                    }

                    let count = try receive(fd, into: &buffer)
                    if count > 0 {
                        let samples = decoder.receive(buffer.prefix(count))
                        if let status = decoder.outputStatus, decoder.outputStatusRevision != outputRevision {
                            outputRevision = decoder.outputStatusRevision
                            outputPoll.didReceive()
                            control.publishOutputStatus(status, revision: outputRevision)
                        }
                        if collector.firmwareVersion == nil, let version = decoder.firmwareVersion {
                            collector.noteFirmwareVersion(version)
                        }
                        if !samples.isEmpty {
                            if try await collector.append(samples, dropped: 0, onUpdate: onUpdate) { break }
                            lastResponse = now
                        }
                    }
                    if !control.automaticStopRequested, now - lastResponse >= 7 {
                        if decoder.sawMeasurements && !decoder.hasStatus {
                            throw USBError.noCalibration
                        }
                        throw collector.hasReceivedSamples ? USBError.streamInterrupted : USBError.noMeasurements
                    }
                }
            } catch {
                captureError = error
            }
            return collector.finish(dropped: 0, error: captureError) {
                // A partial frame may still be on the wire when a stop timer expires.
                guard !commandWriteFailed else { return .unconfirmed(.communication) }
                return collector.shutDownOutput(statusRequest: Data(SerialDecoder.statusRequest), send: { request in
                    try send(request, to: fd, operation: tr("发送关闭输出请求"))
                }) {
                    let count = try receive(fd, into: &buffer)
                    guard count > 0 else { return nil }
                    _ = decoder.receive(buffer.prefix(count))
                    guard let status = decoder.outputStatus, decoder.outputStatusRevision != outputRevision else { return nil }
                    outputRevision = decoder.outputStatusRevision
                    return .status(status)
                }
            }
        } catch {
            return CaptureResult(recording: nil, droppedFrames: 0,
                                 issue: Task.isCancelled ? nil : error.localizedDescription,
                                 errorCode: Task.isCancelled ? nil : CaptureDiagnostics.code(error),
                                 stopReason: control.finishCapture())
        }
    }

    func send(_ bytes: some ContiguousBytes, to fd: Int32, operation: String,
              timeoutMilliseconds: Int32 = 250) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMilliseconds) / 1000
        try bytes.withUnsafeBytes { raw in
            guard let start = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw serialError(operation, ETIMEDOUT) }
                let written = write(fd, start.advanced(by: offset), raw.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                let reason = errno
                if written < 0, reason == EINTR { continue }
                guard written == 0 || reason == EAGAIN else { throw serialError(operation, reason) }

                let milliseconds = ((deadline - ProcessInfo.processInfo.systemUptime) * 1000).rounded(.up)
                guard milliseconds > 0 else { throw serialError(operation, ETIMEDOUT) }
                var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&event, 1, Int32(milliseconds))
                if ready < 0, errno != EINTR { throw serialError(operation, errno) }
                if event.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                    throw serialError(operation, ENXIO)
                }
            }
        }
    }

    func receive(_ fd: Int32, into buffer: inout [UInt8], timeoutMilliseconds: Int32 = 160) throws -> Int {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, timeoutMilliseconds)
        if ready < 0, errno != EINTR { throw serialError(tr("等待串口数据"), errno) }
        guard ready > 0 else { return 0 }
        if descriptor.revents & Int16(POLLIN) != 0 {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 { return count }
            if count < 0, errno != EINTR, errno != EAGAIN { throw serialError(tr("读取串口"), errno) }
        }
        if descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { throw serialError(tr("串口已断开"), ENXIO) }
        return 0
    }

    func serialError(_ action: String, _ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: tr("\(action)失败（\(String(cString: strerror(code)))）。")])
    }
}

struct SerialDecoder {
    static let statusRequest: [UInt8] = [0xaa, 0x55, 0x00, 0x04, 0x0d, 0x0a]
    static let versionRequest: [UInt8] = [0xaa, 0x55, 0x00, 0x03, 0x0d, 0x0a]
    static let firmwareUpdateRequest: [UInt8] = [0xaa, 0x55, 0x00, 0x05, 0x0d, 0x0a]
    private static let currentScale = [0.05, 0.5, 50.0, 500.0]
    private static let alternateScale = [0.0, 0.049234, 4.9234, 492.34]

    private struct Status {
        let voltageMillivolts: UInt16
        let currentSetting: UInt16
        let outputOn: Bool
        let corrections: [Double]
    }

    private var buffer: [UInt8] = []
    private var sampleIndex = 0
    private var status: Status?
    private(set) var sawMeasurements = false
    private(set) var firmwareVersion: String?
    private(set) var outputStatus: InstrumentOutputStatus?
    private(set) var outputStatusRevision: UInt64 = 0
    private(set) var updateReplyRevision: UInt64 = 0
    var hasStatus: Bool { status != nil }

    mutating func receive(_ bytes: ArraySlice<UInt8>) -> [Reading] {
        buffer.append(contentsOf: bytes)
        var output: [Reading] = []
        var index = 0
        while index + 2 <= buffer.count {
            guard buffer[index] == 0x55, buffer[index + 1] == 0xaa else { index += 1; continue }
            guard index + 72 <= buffer.count else { break }
            let length = Int(buffer[index + 2]) + 3
            guard length <= 67, buffer[index + 70] == 0x0d, buffer[index + 71] == 0x0a else {
                index += 1
                continue
            }
            let payloadStart = index + 3
            let frame = Array(buffer[payloadStart..<(payloadStart + length)])
            switch frame[0] {
            case 3 where frame.count == 9:
                if let version = decodeFirmwareVersion(frame[3..<8]) { firmwareVersion = version }
            case 4 where frame.count == 51:
                parseStatus(frame)
            case 5 where frame.count == 9:
                updateReplyRevision &+= 1
            case 1 where frame.count == 67:
                sawMeasurements = true
                output += parseMeasurements(frame)
            default:
                break
            }
            index += 72
        }
        buffer.removeFirst(index)
        return output
    }

    private mutating func parseStatus(_ frame: [UInt8]) {
        let corrections = (0..<4).map { index -> Double in
            let start = 35 + index * 4
            let bits = UInt32(read16(frame, at: start)) << 16 | UInt32(read16(frame, at: start + 2))
            return Double(Float(bitPattern: bits))
        }
        guard corrections.allSatisfy(\.isFinite) else { return }
        status = Status(voltageMillivolts: read16(frame, at: 26), currentSetting: read16(frame, at: 24),
                        outputOn: frame[28] == 1, corrections: corrections)
        if frame[1] == 1, frame[23] <= 1, frame[28] <= 2 {
            let scale: UInt32 = frame[23] == 0 ? 1 : 1000
            let state = OutputState(microamps: UInt32(read16(frame, at: 24)) * scale,
                                    millivolts: UInt32(read16(frame, at: 26)), enabled: frame[28] == 1)
            outputStatus = InstrumentOutputStatus(state: state, charging: frame[28] == 2)
            outputStatusRevision &+= 1
        }
    }

    private mutating func parseMeasurements(_ frame: [UInt8]) -> [Reading] {
        let model = frame[1]
        let range = Int(frame[2])
        guard (model == 1 && status != nil) || model == 2 else { return [] }
        let first = sampleIndex
        sampleIndex += 16
        return (0..<16).map { index in
            let voltage = Double(read16(frame, at: 3 + index * 4)) * 0.001221
            let currentCode = read16(frame, at: 5 + index * 4)
            let current: Double
            if model == 1, let status {
                let applyCorrection = Double(status.voltageMillivolts) - voltage * 1000 <= 50 || !status.outputOn
                if range == 2, status.currentSetting <= 199 {
                    let adjustment = applyCorrection ? (Double(status.currentSetting) * 2 + 130) / 1000 : 0
                    current = Double(currentCode) * 0.05 - adjustment
                } else if range < Self.currentScale.count {
                    let adjustment = applyCorrection ? status.corrections[range] / 1000 : 0
                    current = Double(currentCode) * Self.currentScale[range] / 1000 - adjustment
                } else {
                    current = 0
                }
            } else {
                current = Double(currentCode & 0x3fff) * Self.alternateScale[Int(currentCode >> 14)] / 1000
            }
            return Reading(time: Double(first + index) * Recording.sampleInterval,
                           voltage: voltage, current: max(0, current))
        }
    }

    private func read16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }
}
