import Foundation

struct USBDFUUpgradeTests {
    static func run(_ root: URL) async throws {
        let payload = Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
        let update = DeviceProtocol.firmwareUpdateRequest
        precondition(update == [0x55, 0xaa, 0x40, 0x05] + [UInt8](repeating: 0, count: 58) + [0x0a, 0x0d])
        let descriptor = Data([3, 0xff, 0, 9, 0x21, 1, 0, 0, 4, 0, 0x10, 1])
        precondition(USBDFUDescriptor(descriptor)?.transferSize == 4)
        precondition(USBDFUDescriptor(Data([9, 0x21, 1])) == nil)
        precondition(USBDFUDescriptor(Data([9, 0x21, 1, 0, 0, 4, 0, 0x1a, 1])) == nil)
        let statusSetup = USBDFURequest.status.setup
        precondition(statusSetup.type == 0xa1 && statusSetup.command == 3 && statusSetup.length == 6)

        for model in [OutputModel.cc, .pro, .plus] {
            let fixture = Fixture(model: model)
            let image = USBFirmwareImage(model: model, version: "2.1.4", payload: payload)
            let token = FirmwareCancellation()
            var stages: [FirmwareProgress] = []
            let result = try await USBFirmwareUpgrade.run(image, on: fixture.runtime, transport: fixture, cancellation: token,
                                                           progress: { stages.append($0) }, pause: {})
            precondition(result == .verified("2.1.4") && !token.canCancel)
            precondition(fixture.resetCount == 1 && fixture.entered && fixture.readVersion)
            precondition(fixture.requests == [
                .status, .clearStatus, .status, .download(0, payload.prefix(4)), .status, .status,
                .download(1, payload.subdata(in: 4..<8)), .status, .status, .download(2, payload.suffix(2)),
                .status, .status, .download(3, Data()), .status, .status
            ])
            precondition(stages == [.entering, .writing(0, 10), .writing(4, 10), .writing(8, 10), .writing(10, 10), .restarting, .readingVersion])
        }

        let image = USBFirmwareImage(model: .pro, version: "2.1.4", payload: payload)
        let cancelled = Fixture(model: .pro)
        let token = FirmwareCancellation()
        do {
            _ = try await USBFirmwareUpgrade.run(image, on: cancelled.runtime, transport: cancelled, cancellation: token,
                                                 progress: { if $0 == .entering { token.cancel() } }, pause: {})
            preconditionFailure("cancelled update started")
        } catch is CancellationError {
            precondition(!cancelled.entered && cancelled.requests.isEmpty)
        }

        let unplug = Fixture(model: .pro)
        unplug.unplugDuringWrite = true
        do {
            _ = try await USBFirmwareUpgrade.run(image, on: unplug.runtime, transport: unplug, cancellation: .init(),
                                                 progress: { _ in }, pause: {})
            preconditionFailure("mid-write disconnect accepted")
        } catch USBError.library(let code) {
            precondition(code == LIBUSB_ERROR_NO_DEVICE.rawValue && unplug.resetCount == 0 && !unplug.readVersion)
        }

        let otherPort = Fixture(model: .pro)
        otherPort.onlyOtherPort = true
        do {
            _ = try await USBFirmwareUpgrade.run(image, on: otherPort.runtime, transport: otherPort, cancellation: .init(),
                                                 progress: { _ in }, pause: {})
            preconditionFailure("found a bootloader on a different port")
        } catch USBFirmwareUpgradeError.noBootloader {
            precondition(otherPort.requests.isEmpty)
        }

        let wrong = Fixture(model: .pro)
        wrong.startInBootloader = true
        wrong.reportedVersion = "1.0.1"
        let mismatch = try await USBFirmwareUpgrade.run(image, on: wrong.boot, transport: wrong, cancellation: .init(),
                                                         progress: { _ in }, pause: {})
        precondition(mismatch == .wrongVersion("1.0.1", "2.1.4") && !wrong.entered)

        let waiting = Fixture(model: .pro)
        waiting.stayInBootloader = true
        let reboot = try await USBFirmwareUpgrade.run(image, on: waiting.runtime, transport: waiting, cancellation: .init(),
                                                       progress: { _ in }, pause: {})
        precondition(reboot == .needsRestart && !waiting.readVersion)
        print("PASS: USB DFU framing, CC/Pro/Plus re-enumeration, block order, cancellation, unplug, resume and version verification")

        try await plusFileUpgrade(root)
    }

    private static func plusFileUpgrade(_ root: URL) async throws {
        var payload = Data()
        payload.appendLE(UInt32(0x2001_0000))
        payload.appendLE(UInt32(0x0800_300d))
        payload.append(contentsOf: 0..<67)
        var withSuffix = payload
        for field: UInt16 in [0x0103, 0x7306, 0x1209, 0x0100] { withSuffix.appendLE(field) }
        withSuffix.append(contentsOf: [0x55, 0x46, 0x44, 16])
        withSuffix.appendLE(firmwareCRC(withSuffix))

        let file = root.appendingPathComponent("synthetic-plus-firmware.bin")
        try withSuffix.write(to: file)
        let inspection = try FirmwareInspection.inspect(file, target: .plus)
        precondition(inspection.model == .plus && inspection.version == "DFU bcdDevice 0x0103")
        for otherModel in [OutputModel.cc, .pro] {
            do {
                _ = try FirmwareInspection.inspect(file, target: otherModel, expectedDigest: inspection.sha256)
                preconditionFailure("Plus DFU suffix accepted for another model")
            } catch FirmwareInspectionError.wrongDevice { }
        }

        let image = try FirmwareInspection.prepareUSBUpgrade(file, target: .plus, expectedDigest: "", inspectedDigest: inspection.sha256)
        precondition(image.version == nil && image.payload == payload)
        let fixture = Fixture(model: .plus)
        let result = try await USBFirmwareUpgrade.run(image, on: fixture.runtime, transport: fixture, cancellation: .init(),
                                                       progress: { _ in }, pause: {})
        var expectedDownloads = stride(from: 0, to: payload.count, by: 4).map { offset in
            USBDFURequest.download(UInt16(offset / 4), payload.subdata(in: offset..<min(offset + 4, payload.count)))
        }
        expectedDownloads.append(.download(UInt16(expectedDownloads.count), Data()))
        let downloads = fixture.requests.filter { request in
            if case .download = request { return true }
            return false
        }
        precondition(downloads == expectedDownloads && fixture.entered && fixture.resetCount == 1 && fixture.readVersion)
        precondition(result == .restarted("2.1.4"))
        print("PASS: Plus local firmware preflight, model rejection, suffix removal, DFU write and version readback")
    }

    private final class Fixture: USBFirmwareTransport, USBDFULink {
        let runtime: USBDevice
        let boot: USBDevice
        let descriptor = USBDFUDescriptor(Data([9, 0x21, 1, 0, 0, 4, 0, 0x10, 1]))!
        var requests: [USBDFURequest] = []
        var entered = false
        var readVersion = false
        var resetCount = 0
        var reportedVersion = "2.1.4"
        var startInBootloader = false
        var unplugDuringWrite = false
        var onlyOtherPort = false
        var stayInBootloader = false
        private var state = USBDFUStatus.State.error

        init(model: OutputModel) {
            let product = model.firmwareUSBProduct!
            runtime = USBDevice(productID: product - 1, bus: 1, address: 10, productName: model.rawValue, portPath: [4, 1])
            boot = USBDevice(productID: product, bus: 1, address: 11, productName: "DFU", portPath: [4, 1])
        }

        func devices(for model: OutputModel) throws -> [USBDevice] {
            let other = USBDevice(productID: boot.productID, bus: 1, address: 17, productName: "Other", portPath: [4, 2])
            if resetCount > 0, !stayInBootloader {
                return [other, USBDevice(productID: runtime.productID, bus: 1, address: 22,
                                         productName: runtime.productName, portPath: runtime.portPath)]
            }
            if entered || startInBootloader { return onlyOtherPort ? [other] : [other, boot] }
            return [other, runtime]
        }

        func enter(_ device: USBDevice) throws {
            precondition(device == runtime)
            entered = true
        }

        func write(_ payload: Data, to device: USBDevice, beforeWrite: () throws -> Void, progress: (Int) async -> Void) async throws {
            precondition(device == boot)
            try await USBDFUDownload.write(payload, to: self, beforeWrite: beforeWrite, progress: progress)
        }

        func version(of device: USBDevice) throws -> String? {
            precondition(device.address == 22 && device.portPath == runtime.portPath)
            readVersion = true
            return reportedVersion
        }

        func control(_ request: USBDFURequest) throws -> Data {
            requests.append(request)
            switch request {
            case .status:
                let reply = Data([state == .error ? 8 : 0, 1, 0, 0, state.rawValue, 0])
                if state == .downloadBusy { state = .downloadIdle }
                if state == .manifest { state = .waitReset }
                return reply
            case .clearStatus, .abort:
                state = .idle
            case .download(_, let contents):
                if unplugDuringWrite { throw USBError.library(LIBUSB_ERROR_NO_DEVICE.rawValue) }
                state = contents.isEmpty ? .manifest : .downloadBusy
            }
            return Data()
        }

        func reset() throws { resetCount += 1 }
    }
}
