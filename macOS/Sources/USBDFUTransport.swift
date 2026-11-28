import Foundation

struct USBDFUTransport: USBFirmwareTransport {
    func devices(for model: OutputModel) throws -> [USBDevice] {
        guard let product = model.firmwareUSBProduct else { return [] }
        return try USBDevice.available(productIDs: [product - 1, product])
    }

    func enter(_ device: USBDevice) throws { try device.enterFirmwareUpgrade() }

    func write(_ payload: Data, to device: USBDevice, beforeWrite: () throws -> Void, progress: (Int) async -> Void) async throws {
        let connection = try USBDFUConnection(device)
        try await USBDFUDownload.write(payload, to: connection, beforeWrite: beforeWrite, progress: progress)
    }

    func version(of device: USBDevice) throws -> String? { try device.readFirmwareVersion() }
}

private final class USBDFUConnection: USBDFULink {
    let descriptor: USBDFUDescriptor
    private let context: OpaquePointer
    private let handle: OpaquePointer
    private let interface: UInt8

    init(_ device: USBDevice) throws {
        var context: OpaquePointer?
        let status = libusb_init(&context)
        guard status == 0, let context else { throw USBError.library(status) }
        do {
            let handle = try USBDevice.openHandle(for: device, in: context)
            do {
                guard let native = libusb_get_device(handle) else { throw USBError.disconnected }
                let (interface, descriptor, alternateSelectionNeeded) = try Self.downloadInterface(native)
                let claimed = libusb_claim_interface(handle, Int32(interface))
                guard claimed == 0 else { throw USBError.library(claimed) }
                let selected = alternateSelectionNeeded ? libusb_set_interface_alt_setting(handle, Int32(interface), 0) : 0
                guard selected == 0 else {
                    libusb_release_interface(handle, Int32(interface))
                    throw USBError.library(selected)
                }
                self.context = context
                self.handle = handle
                self.interface = interface
                self.descriptor = descriptor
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
        libusb_release_interface(handle, Int32(interface))
        libusb_close(handle)
        libusb_exit(context)
    }

    func control(_ request: USBDFURequest) throws -> Data {
        let setup = request.setup
        var buffer = setup.type == 0xa1 ? Data(repeating: 0, count: setup.length) : setup.data
        let transferred = buffer.withUnsafeMutableBytes { bytes in
            libusb_control_transfer(handle, setup.type, setup.command, setup.value, UInt16(interface),
                                    bytes.bindMemory(to: UInt8.self).baseAddress, UInt16(setup.length), 5000)
        }
        guard transferred >= 0 else { throw USBError.library(transferred) }
        guard transferred == setup.length else { throw USBFirmwareUpgradeError.invalidReply }
        return buffer
    }

    func reset() throws {
        let result = libusb_reset_device(handle)
        guard result == 0 || result == LIBUSB_ERROR_NOT_FOUND.rawValue else { throw USBError.library(result) }
    }

    private static func downloadInterface(_ device: OpaquePointer) throws -> (UInt8, USBDFUDescriptor, Bool) {
        var pointer: UnsafeMutablePointer<libusb_config_descriptor>?
        let result = libusb_get_active_config_descriptor(device, &pointer)
        guard result == 0, let pointer else { throw USBError.library(result) }
        defer { libusb_free_config_descriptor(pointer) }
        let configuration = pointer.pointee
        func descriptor(_ extra: UnsafePointer<UInt8>?, _ length: Int32) -> USBDFUDescriptor? {
            guard let extra, length > 0 else { return nil }
            return USBDFUDescriptor(Data(bytes: extra, count: Int(length)))
        }
        var interfaces: [(UInt8, USBDFUDescriptor, Bool)] = []
        for index in 0..<Int(configuration.bNumInterfaces) {
            let interface = configuration.interface[index]
            for slot in 0..<Int(interface.num_altsetting) {
                let setting = interface.altsetting[slot]
                guard setting.bInterfaceClass == 0xfe, setting.bInterfaceSubClass == 1,
                      setting.bInterfaceProtocol == 2 || setting.bInterfaceProtocol == 0,
                      setting.bAlternateSetting == 0,
                      let dfu = descriptor(setting.extra, setting.extra_length) ?? descriptor(configuration.extra, configuration.extra_length) else { continue }
                interfaces.append((setting.bInterfaceNumber, dfu, interface.num_altsetting > 1))
            }
        }
        guard interfaces.count == 1, let target = interfaces.first else { throw USBFirmwareUpgradeError.unsupportedDFU }
        return target
    }
}
