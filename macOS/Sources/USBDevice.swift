import Foundation

struct USBDevice: Hashable, Identifiable {
    let productID: UInt16
    let bus: UInt8
    let address: UInt8
    let productName: String
    var portPath: [UInt8] = []
    var serialNumber: String? = nil

    var id: String { "\(bus):\(address)" }
    var title: String { tr("\(productName) · USB \(bus):\(address)") }

    var model: OutputModel? {
        switch productID {
        case 0x7301: return .cc
        case 0x7303: return .pro
        case 0x7305: return .plus
        default: return nil
        }
    }

    private var protocolModel: UInt8? {
        switch model {
        case .cc: return 4
        case .pro: return 2
        case .plus: return 5
        default: return nil
        }
    }

    static func available(productIDs: [UInt16] = [0x7301, 0x7303, 0x7305]) throws -> [USBDevice] {
        try withDevices { devices in
            devices.compactMap { device in
                var descriptor = libusb_device_descriptor()
                guard libusb_get_device_descriptor(device, &descriptor) == 0,
                      descriptor.idVendor == 0x1209,
                      productIDs.contains(descriptor.idProduct) else { return nil }
                let fallback = [0x7301: "IoT Power CC", 0x7303: "IoT Power Pro", 0x7305: "IoT Power Plus"]
                var name = fallback[Int(descriptor.idProduct)] ?? "IoT Power"
                var serialNumber: String?
                var handle: OpaquePointer?
                if (descriptor.iProduct != 0 || descriptor.iSerialNumber != 0), libusb_open(device, &handle) == 0, let handle {
                    defer { libusb_close(handle) }
                    if descriptor.iProduct != 0 {
                        var bytes = [UInt8](repeating: 0, count: 256)
                        let size = libusb_get_string_descriptor_ascii(handle, descriptor.iProduct, &bytes, Int32(bytes.count))
                        if size > 0, let product = String(bytes: bytes.prefix(Int(size)), encoding: .utf8) {
                            name = product
                        }
                    }
                    serialNumber = readSerialNumber(descriptor.iSerialNumber, from: handle)
                }
                return USBDevice(productID: descriptor.idProduct, bus: libusb_get_bus_number(device),
                                 address: libusb_get_device_address(device), productName: name, portPath: portPath(for: device),
                                 serialNumber: serialNumber)
            }.sorted { $0.id < $1.id }
        }
    }

    private static func readSerialNumber(_ index: UInt8, from handle: OpaquePointer) -> String? {
        guard index != 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 256)
        let languages = libusb_get_string_descriptor(handle, 0, 0, &bytes, Int32(bytes.count))
        guard languages >= 4, bytes[0] == UInt8(clamping: languages), bytes[1] == 3, languages.isMultiple(of: 2) else { return nil }
        let language = UInt16(bytes[2]) | UInt16(bytes[3]) << 8
        let length = libusb_get_string_descriptor(handle, index, language, &bytes, Int32(bytes.count))
        guard length > 2, bytes[0] == UInt8(clamping: length), bytes[1] == 3, length.isMultiple(of: 2) else { return nil }
        return String(bytes: bytes[2..<Int(length)], encoding: .utf16LittleEndian)
    }

    private static func portPath(for device: OpaquePointer) -> [UInt8] {
        var ports = [UInt8](repeating: 0, count: 8)
        let count = libusb_get_port_numbers(device, &ports, Int32(ports.count))
        return count > 0 ? Array(ports.prefix(Int(count))) : []
    }

    static func openHandle(for target: USBDevice, in context: OpaquePointer) throws -> OpaquePointer {
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(context, &list)
        guard count >= 0, let list else { throw USBError.library(Int32(count)) }
        defer { libusb_free_device_list(list, 1) }
        guard let selected = (0..<count).compactMap({ list[$0] }).first(where: { device in
            var descriptor = libusb_device_descriptor()
            return libusb_get_bus_number(device) == target.bus
                && libusb_get_device_address(device) == target.address
                && libusb_get_device_descriptor(device, &descriptor) == 0
                && descriptor.idVendor == 0x1209 && descriptor.idProduct == target.productID
                && (target.portPath.isEmpty || portPath(for: device) == target.portPath)
        }) else { throw USBError.disconnected }
        var handle: OpaquePointer?
        let opened = libusb_open(selected, &handle)
        guard opened == 0, let handle else { throw USBError.library(opened) }
        return handle
    }

    func enterFirmwareUpgrade() throws {
        let connection = try Connection(device: self)
        try connection.send(DeviceProtocol.firmwareUpdateRequest)
    }

    func readFirmwareVersion() throws -> String? {
        let connection = try Connection(device: self)
        var decoder = DeviceProtocol()
        decoder.expectedModel = protocolModel
        var bytes = [UInt8](repeating: 0, count: 16_384)
        let start = ProcessInfo.processInfo.systemUptime
        var nextRequest = start
        while ProcessInfo.processInfo.systemUptime - start < 2 {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextRequest {
                try connection.send(DeviceProtocol.versionRequest)
                nextRequest = now + 0.5
            }
            let received = try connection.read(into: &bytes)
            _ = decoder.receive(bytes.prefix(received))
            if let version = decoder.firmwareVersion { return version }
        }
        return nil
    }

    func capture(options: CaptureOptions, control: CaptureControl = CaptureControl(),
                 onReady: @MainActor () -> Void = {},
                 onUpdate: @MainActor (CaptureUpdate) -> Void) async -> CaptureResult {
        var decoder = DeviceProtocol()
        decoder.expectedModel = protocolModel
        do {
            let connection = try Connection(device: self)
            let collector = try CaptureCollector(name: productName, model: model, options: options, control: control)
            await onReady()
            var storage = [UInt8](repeating: 0, count: 16_384)
            var lastResponse = ProcessInfo.processInfo.systemUptime
            var nextRequest = lastResponse
            var nextVersionRequest = lastResponse
            var versionAttempts = 0
            var outputPoll = InstrumentStatusPoll()
            var outputRevision: UInt64 = 0
            var batteryReplyRevision: UInt64 = 0
            var captureError: Error?
            do {
                while !Task.isCancelled, !control.automaticStopRequested {
                    let now = ProcessInfo.processInfo.systemUptime
                    if !collector.hasReceivedSamples, now >= nextRequest {
                        try connection.send(DeviceProtocol.statusRequest(plus: decoder.needsPlusCalibration))
                        nextRequest = now + 0.5
                    }
                    if outputPoll.shouldSend(generation: control.outputStatusRequest, now: now) {
                        try? connection.send(model == .cc ? DeviceProtocol.ppsRequest : DeviceProtocol.statusRequest())
                    }
                    if let operation = control.nextOutputAction(model: model, now: now), !Task.isCancelled {
                        let request: [UInt8]
                        switch operation.action {
                        case .query: request = model == .cc ? DeviceProtocol.ppsRequest : DeviceProtocol.statusRequest()
                        case .write(let bytes): request = Array(bytes)
                        }
                        do { try connection.send(request) }
                        catch { control.failOutputChange(operation.id, error: .communication) }
                    }
                    if model == .pro, let (id, frame) = control.nextBatteryFrame(now: now), !Task.isCancelled {
                        do { try connection.send(Array(frame)) }
                        catch { control.failBatteryChange(id, error: .communication) }
                    }
                    if model == .cc {
                        control.sendCCCommand(firmwareVersion: decoder.firmwareVersion, send: connection.send)
                    }
                    if options.readFirmwareVersion, collector.hasReceivedSamples, decoder.firmwareVersion == nil,
                       versionAttempts < 3, now >= nextVersionRequest {
                        try? connection.send(DeviceProtocol.versionRequest)
                        versionAttempts += 1
                        nextVersionRequest = now + 0.5
                    }
                    let count = try connection.read(into: &storage)
                    if count > 0 {
                        let samples = decoder.receive(storage.prefix(count))
                        if decoder.batteryReplyRevision != batteryReplyRevision {
                            batteryReplyRevision = decoder.batteryReplyRevision
                            control.receiveBatteryReply(now: ProcessInfo.processInfo.systemUptime)
                        }
                        if let status = decoder.outputStatus, decoder.outputStatusRevision != outputRevision {
                            outputRevision = decoder.outputStatusRevision
                            outputPoll.didReceive()
                            control.publishOutputStatus(status, revision: outputRevision)
                        }
                        if collector.firmwareVersion == nil, let version = decoder.firmwareVersion {
                            collector.noteFirmwareVersion(version)
                        }
                        if !samples.isEmpty {
                            if try await collector.append(samples, dropped: decoder.skippedPackets, onUpdate: onUpdate) {
                                break
                            }
                            lastResponse = now
                        }
                    }
                    if !control.automaticStopRequested, now - lastResponse >= 7 {
                        if !collector.hasReceivedSamples, decoder.receivedMeasurementFrame {
                            throw USBError.noCalibration
                        }
                        throw collector.hasReceivedSamples ? USBError.streamInterrupted : USBError.noMeasurements
                    }
                }
            } catch {
                captureError = error
            }
            let dropped = decoder.skippedPackets
            return collector.finish(dropped: dropped, error: captureError) {
                collector.shutDownOutput(statusRequest: Data(DeviceProtocol.statusRequest()),
                                        send: { try connection.send(Array($0)) }) {
                    let count = try connection.read(into: &storage)
                    guard count > 0 else { return nil }
                    _ = decoder.receive(storage.prefix(count))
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

    private static func withDevices<T>(_ body: ([OpaquePointer]) throws -> T) throws -> T {
        var context: OpaquePointer?
        let initialized = libusb_init(&context)
        guard initialized == 0, let context else { throw USBError.library(initialized) }
        defer { libusb_exit(context) }
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(context, &list)
        guard count >= 0, let list else { throw USBError.library(Int32(count)) }
        defer { libusb_free_device_list(list, 1) }
        return try body((0..<count).compactMap { list[$0] })
    }

    private final class Connection {
        let context: OpaquePointer
        let handle: OpaquePointer
        let interface: Int32
        let input: UInt8
        let output: UInt8

        init(device: USBDevice) throws {
            // Keep a dedicated libusb context open for the lifetime of the handle.
            var context: OpaquePointer?
            let initialized = libusb_init(&context)
            guard initialized == 0, let context else { throw USBError.library(initialized) }
            do {
                let handle = try USBDevice.openHandle(for: device, in: context)
                do {
                    guard let selected = libusb_get_device(handle) else { throw USBError.disconnected }
                    let endpoints = try Self.findEndpoints(selected)
                    let claimed = libusb_claim_interface(handle, endpoints.interface)
                    guard claimed == 0 else { throw USBError.library(claimed) }
                    if endpoints.alternate != 0 {
                        let selected = libusb_set_interface_alt_setting(handle, endpoints.interface, endpoints.alternate)
                        if selected != 0 {
                            libusb_release_interface(handle, endpoints.interface)
                            throw USBError.library(selected)
                        }
                    }
                    self.context = context
                    self.handle = handle
                    self.interface = endpoints.interface
                    self.input = endpoints.input
                    self.output = endpoints.output
                } catch {
                    libusb_close(handle)
                    throw error
                }
            } catch {
                libusb_exit(context)
                throw error
            }
        }


        deinit {
            libusb_release_interface(handle, interface)
            libusb_close(handle)
            libusb_exit(context)
        }

        private static func findEndpoints(_ device: OpaquePointer) throws ->
            (interface: Int32, alternate: Int32, input: UInt8, output: UInt8)
        {
            var pointer: UnsafeMutablePointer<libusb_config_descriptor>?
            let result = libusb_get_active_config_descriptor(device, &pointer)
            guard result == 0, let pointer else { throw USBError.library(result) }
            defer { libusb_free_config_descriptor(pointer) }

            let configuration = pointer.pointee
            var candidates: [(interface: Int32, alternate: Int32, input: UInt8, output: UInt8)] = []
            for index in 0..<Int(configuration.bNumInterfaces) {
                let interface = configuration.interface[index]
                for slot in 0..<Int(interface.num_altsetting) {
                    let setting = interface.altsetting[slot]
                    guard setting.bInterfaceClass == 0xff else { continue }
                    var input: UInt8?
                    var output: UInt8?
                    for endpointIndex in 0..<Int(setting.bNumEndpoints) {
                        let endpoint = setting.endpoint[endpointIndex]
                        guard endpoint.bmAttributes & 3 == 2 else { continue }
                        if endpoint.bEndpointAddress & 0x80 == 0 {
                            output = endpoint.bEndpointAddress
                        } else {
                            input = endpoint.bEndpointAddress
                        }
                    }
                    if let input, let output {
                        candidates.append((Int32(setting.bInterfaceNumber), Int32(setting.bAlternateSetting), input, output))
                    }
                }
            }
            guard let endpoints = candidates.first(where: { $0.alternate == 0 }) ?? candidates.first else {
                throw USBError.noInterface
            }
            return endpoints
        }

        func send(_ request: [UInt8]) throws {
            var bytes = request
            var sent: Int32 = 0
            let result = libusb_bulk_transfer(handle, output, &bytes, Int32(bytes.count), &sent, 250)
            guard result == 0 else { throw USBError.library(result) }
            guard sent == bytes.count else { throw USBError.shortWrite }
        }

        func read(into bytes: inout [UInt8]) throws -> Int {
            var count: Int32 = 0
            let size = Int32(bytes.count)
            let result = libusb_bulk_transfer(handle, input, &bytes, size, &count, 160)
            if result == 0 || result == LIBUSB_ERROR_TIMEOUT.rawValue { return Int(count) }
            throw USBError.library(result)
        }
    }
}

enum USBError: LocalizedError {
    case disconnected, noInterface, noCalibration, noMeasurements, streamInterrupted, shortWrite, library(Int32)

    var errorDescription: String? {
        switch self {
        case .disconnected: return tr("设备已断开，请重新连接。")
        case .noInterface: return tr("设备未提供兼容的 USB Bulk 接口。")
        case .noCalibration: return tr("收到了采样帧，但未读到可用的设备校准参数。")
        case .noMeasurements: return tr("等待采样超时。请确认数据线接入设备的 PC 口。")
        case .streamInterrupted: return tr("采样已中断。此前收到的数据仍可导出。")
        case .shortWrite: return tr("读取设备状态的请求未完整发送。")
        case .library(let code):
            if code == LIBUSB_ERROR_NO_DEVICE.rawValue { return tr("USB 设备已断开。") }
            if code == LIBUSB_ERROR_ACCESS.rawValue { return tr("macOS 未允许访问此 USB 设备。") }
            if code == LIBUSB_ERROR_BUSY.rawValue { return tr("USB 接口已被其他程序占用。") }
            return tr("USB 通信失败（\(String(cString: libusb_error_name(code)))）。")
        }
    }
}
