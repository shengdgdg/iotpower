import Foundation

struct FirmwareTests {
    static func run(_ root: URL) throws {
        versionComparison()
        try srecords(root)
        try usbSuffix(root)
        try startupPreview()
        let reference = root.appendingPathComponent("FirmwareReference", isDirectory: true)
        if FileManager.default.fileExists(atPath: reference.path) { try embeddedPackages(reference) }
        print("PASS: firmware S-record, DFU checksum and model, SHA-256, and both LVGL startup previews")
    }

    private static func versionComparison() {
        precondition(FirmwareVersionStatus.compare("1.2.9", to: OutputModel.cc.embeddedFirmwareVersion) == .older)
        precondition(FirmwareVersionStatus.compare("1.3.2", to: OutputModel.cc.embeddedFirmwareVersion) == .matching)
        precondition(FirmwareVersionStatus.compare("1.10.0", to: OutputModel.cc.embeddedFirmwareVersion) == .newer)
        precondition(FirmwareVersionStatus.compare("2.1.3", to: OutputModel.v1.embeddedFirmwareVersion) == .older)
        precondition(FirmwareVersionStatus.compare("1.0.2", to: OutputModel.pro.embeddedFirmwareVersion) == .newer)
        precondition(FirmwareVersionStatus.compare("1.0.1", to: OutputModel.plus.embeddedFirmwareVersion) == .noReference)
        precondition(FirmwareVersionStatus.compare(nil, to: OutputModel.cc.embeddedFirmwareVersion) == .unread)
        for unrecognized in ["", "0.0.0", "2..1", "v2.1.4", "1.2.3.4", "9223372036854775807.1.2.3"] {
            precondition(FirmwareVersionStatus.compare(unrecognized, to: "2.1.4") == .unrecognized)
        }
        print("PASS: embedded firmware reference comparison, missing Plus reference and invalid versions")
    }

    private static func srecords(_ root: URL) throws {
        let good = Data("S1078000010203046E\r\nS90380007C\r\n".utf8)
        let info = try FirmwareInspection.inspect(good, target: .v1)
        precondition(info.payloadBytes == 4 && info.addressRange == 0x8000...0x8003)
        precondition(info.model == nil && info.version == nil)
        let repeated = Data("S1078000010203046E\nS1078000010203046E\nS90380007C\n".utf8)
        try expect(.invalidAddress(2)) { _ = try FirmwareInspection.inspect(repeated, target: .v1) }
        let broken = Data("S1078000010203046F\nS90380007C\n".utf8)
        try expect(.invalidRecord(1)) { _ = try FirmwareInspection.inspect(broken, target: .v1) }
        let outOfRange = Data("S1077FFF0102030470\nS90380007C\n".utf8)
        try expect(.invalidAddress(1)) { _ = try FirmwareInspection.inspect(outOfRange, target: .v1) }
        let noEnd = Data("S1078000010203046E\n".utf8)
        try expect(.missingData) { _ = try FirmwareInspection.inspect(noEnd, target: .v1) }
        try expect(.wrongDevice) { _ = try FirmwareInspection.inspect(good, target: .pro) }
        try expect(.invalidDigest) { _ = try FirmwareInspection.inspect(good, target: .v1, expectedDigest: "hello") }
        try expect(.digestMismatch) {
            _ = try FirmwareInspection.inspect(good, target: .v1, expectedDigest: String(repeating: "0", count: 64))
        }
        let checked = try FirmwareInspection.inspect(good, target: .v1, expectedDigest: info.sha256.uppercased())
        precondition(checked.suppliedDigestMatches)
        let replacement = root.appendingPathComponent("v1-transfer.srec")
        let spaced = Data("S107808001020304EE\nS90380007C\n".utf8)
        try spaced.write(to: replacement)
        let sparseInfo = try FirmwareInspection.inspect(spaced, target: .v1)
        let image = try FirmwareInspection.prepareV1Upgrade(replacement, expectedDigest: sparseInfo.sha256, inspectedDigest: sparseInfo.sha256)
        precondition(image.payload.count == 256 && image.payload[0..<128].allSatisfy { $0 == 0 })
        precondition(Array(image.payload[128..<132]) == [1, 2, 3, 4] && image.payload[132...].allSatisfy { $0 == 0 })
    }

    private static func usbSuffix(_ root: URL) throws {
        precondition(firmwareCRC(Data("123456789".utf8)) == 0x340b_c6d9)
        var raw = Data()
        raw.appendLE(UInt32(0x2001_0000))
        raw.appendLE(UInt32(0x0800_300d))
        raw.append(Data(repeating: 0, count: 56))
        let unknown = try FirmwareInspection.inspect(raw, target: .pro)
        precondition(unknown.model == nil && unknown.version == nil && unknown.payloadBytes == 64)
        try expect(.unknownFormat) {
            _ = try FirmwareInspection.inspect(Data(repeating: 0, count: 64), target: .cc)
        }
        func withSuffix(product: UInt16, vendor: UInt16) -> Data {
            var data = raw
            for field in [UInt16(0x0103), product, vendor, 0x0100] { data.appendLE(field) }
            data.append(contentsOf: [0x55, 0x46, 0x44, 16])
            data.appendLE(firmwareCRC(data))
            return data
        }
        var suffix = withSuffix(product: 0x7302, vendor: 0x1209)
        let tagged = try FirmwareInspection.inspect(suffix, target: .cc)
        precondition(tagged.model == .cc && tagged.version == "DFU bcdDevice 0x0103" && tagged.payloadBytes == 64)
        let file = root.appendingPathComponent("test-usb-firmware.bin")
        try suffix.write(to: file)
        let image = try FirmwareInspection.prepareUSBUpgrade(file, target: .cc, expectedDigest: "", inspectedDigest: tagged.sha256)
        precondition(image.model == .cc && image.version == nil && image.payload == raw)
        try raw.write(to: file)
        try expect(.digestMismatch) {
            _ = try FirmwareInspection.prepareUSBUpgrade(file, target: .cc, expectedDigest: "", inspectedDigest: tagged.sha256)
        }
        do {
            _ = try FirmwareInspection.prepareUSBUpgrade(file, target: .pro, expectedDigest: "", inspectedDigest: unknown.sha256)
            preconditionFailure("unidentified image without source digest accepted")
        } catch FirmwareUpgradeError.unverifiedImage { }
        let verified = try FirmwareInspection.prepareUSBUpgrade(file, target: .pro, expectedDigest: unknown.sha256,
                                                                inspectedDigest: unknown.sha256)
        precondition(verified.payload == raw && verified.model == .pro)
        let runtime = try FirmwareInspection.inspect(withSuffix(product: 0x7301, vendor: 0x1209), target: .cc)
        precondition(runtime.model == .cc)
        let wildcard = try FirmwareInspection.inspect(withSuffix(product: 0x7301, vendor: 0xffff), target: .plus)
        precondition(wildcard.model == nil)
        try expect(.wrongDevice) { _ = try FirmwareInspection.inspect(suffix, target: .plus) }
        suffix[32] ^= 0xff
        try expect(.checksum) { _ = try FirmwareInspection.inspect(suffix, target: .cc) }
    }

    private static func artwork(_ format: StartupImageFormat) -> Data {
        var data = Data()
        data.appendLE(format.header)
        data.append(Data(repeating: 0, count: format.byteCount - 4))
        if format == .cc {
            data.replaceSubrange(8..<12, with: [40, 60, 100, 128])
            data[1028] = 1
        } else {
            data.replaceSubrange(4..<8, with: [0, 0xf8, 0x1f, 0])
        }
        return data
    }

    private static func startupPreview() throws {
        for format in StartupImageFormat.allCases {
            let data = artwork(format)
            let source = try StartupImage(data, format: format)
            let preview = try source.preview()
            precondition(preview.width == format.width && preview.height == format.height)
            let rgba = preview.dataProvider?.data as Data?
            let expected: [UInt8] = format == .cc ? [50, 30, 20, 128, 0, 0, 0, 0] : [255, 0, 0, 255, 0, 0, 255, 255]
            precondition(Array(rgba?.prefix(8) ?? Data()) == expected)
            try expect(.invalidStartupImage) { _ = try StartupImage(data.dropLast(), format: format) }
            try expect(.invalidStartupImage) { _ = try StartupImage(data, format: format == .cc ? .pro : .cc) }
        }
        try expect(.unverifiedStartupBase) {
            _ = try StartupImage.package(firmware: Data([1, 2]), format: .cc, image: nil, background: (0, 0, 0))
        }
    }

    private static func embeddedPackages(_ reference: URL) throws {
        let v1 = reference.appendingPathComponent("hex")
        let legacy = try FirmwareInspection.inspect(v1, target: .v1)
        precondition(legacy.model == .v1 && legacy.version == "2.1.4" && legacy.payloadBytes == 50_811)
        precondition(legacy.addressRange == 0x8000...0x1467a)
        let iap = try FirmwareInspection.prepareV1Upgrade(v1, expectedDigest: "", inspectedDigest: legacy.sha256)
        precondition(iap.version == "2.1.4" && iap.payload.count == 50_816 && iap.payload.suffix(5).allSatisfy { $0 == 0 })
        var invalidZip = try Data(contentsOf: v1)
        invalidZip.removeLast(10)
        try expect(.unsupportedArchive) { _ = try FirmwareInspection.inspect(invalidZip, target: .v1) }

        for (format, filename, version) in [(StartupImageFormat.cc, "a9000.bin", "1.3.2"), (.pro, "iotpower-pro.bin", "1.0.1")] {
            let file = reference.appendingPathComponent(filename)
            let base = try Data(contentsOf: file)
            if format == .cc {
                let reset = CCCalibrationFrame.preview([1, 0, 1, 0, 1, 0, 1, 0])!
                let firmwareOffsets = [0x11bc, 0x11d0, 0x11e4, 0x11f8]
                let deviceDefaults = firmwareOffsets.map { base.littleUInt32(at: $0) }
                let hostDefaults = firmwareOffsets.indices.map { reset.bytes.littleUInt32(at: 4 + 8 * $0) }
                precondition(deviceDefaults[0] == 0x3880_0806 && hostDefaults[0] == 0x3880_0801)
                precondition(deviceDefaults.dropFirst().elementsEqual(hostDefaults.dropFirst()))
            }
            let info = try FirmwareInspection.inspect(base, target: format.model)
            precondition(info.model == format.model && info.version == version && info.payloadBytes == base.count)
            let imageToWrite = try FirmwareInspection.prepareUSBUpgrade(file, target: format.model, expectedDigest: "", inspectedDigest: info.sha256)
            precondition(imageToWrite.version == version && imageToWrite.payload == base)
            try expect(.wrongDevice) { _ = try FirmwareInspection.inspect(base, target: format == .cc ? .pro : .cc) }
            let data = artwork(format)
            let image = try StartupImage(data, format: format)
            let package = try StartupImage.package(firmware: base, format: format, image: image, background: (10, 20, 30))
            precondition(package.count == format.slot + data.count && package.prefix(base.count) == base)
            precondition(package[base.count..<format.slot].allSatisfy { $0 == 0xff })
            precondition(package[format.slot..<(format.slot + 4)].elementsEqual([1, 10, 20, 30]))
            precondition(package.dropFirst(format.slot + 4).elementsEqual(data.dropFirst(4)))
            let custom = try FirmwareInspection.inspect(package, target: format.model)
            precondition(custom.model == format.model && custom.version == version)
            let reset = try StartupImage.package(firmware: base, format: format, image: nil, background: (10, 20, 30))
            precondition(reset.count == format.slot + 4 && reset.suffix(4).allSatisfy { $0 == 0 })
            let resetInfo = try FirmwareInspection.inspect(reset, target: format.model)
            precondition(resetInfo.model == format.model)
        }
        print("PASS: Windows embedded V1 LZMA ZIP, CC and Pro images, exact startup and default recovery layout")
    }

    private static func expect(_ expected: FirmwareInspectionError, operation: () throws -> Void) throws {
        do {
            try operation()
            preconditionFailure("expected \(expected)")
        } catch let error as FirmwareInspectionError {
            precondition(error == expected, "expected \(expected), got \(error)")
        }
    }
}
