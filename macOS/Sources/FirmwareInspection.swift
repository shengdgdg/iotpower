import CryptoKit
import Foundation

extension OutputModel {
    var embeddedFirmwareVersion: String? {
        switch self {
        case .v1: return "2.1.4"
        case .cc: return "1.3.2"
        case .pro: return "1.0.1"
        case .plus: return nil
        }
    }

    var firmwareUSBProduct: UInt16? {
        switch self {
        case .v1: return nil
        case .cc: return 0x7302
        case .pro: return 0x7304
        case .plus: return 0x7306
        }
    }

    var firmwareTransport: String {
        guard let product = firmwareUSBProduct else { return tr("V1 串口 IAP") }
        return String(format: tr("USB DFU · 1209:%04X"), product)
    }

    func matchesFirmwareProduct(_ product: UInt16) -> Bool {
        guard let bootloader = firmwareUSBProduct else { return false }
        return product == bootloader || product == bootloader - 1
    }
}

enum FirmwareVersionStatus: Equatable {
    case unread, unrecognized, noReference, older, matching, newer

    static func compare(_ installed: String?, to reference: String?) -> Self {
        guard let installed else { return .unread }
        guard let actual = components(installed) else { return .unrecognized }
        guard let reference, let expected = components(reference) else { return .noReference }
        if actual == expected { return .matching }
        return actual.lexicographicallyPrecedes(expected) ? .older : .newer
    }

    var label: String {
        switch self {
        case .unread: return tr("仪表版本未读到")
        case .unrecognized: return tr("仪表版本无法比较")
        case .noReference: return tr("此型号暂无已核对的参考包")
        case .older: return tr("仪表版本低于参考版本")
        case .matching: return tr("仪表版本与参考版本一致")
        case .newer: return tr("仪表版本高于参考版本")
        }
    }

    private static func components(_ version: String) -> [Int]? {
        let fields = version.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3 else { return nil }
        let values = fields.compactMap { field -> Int? in
            guard !field.isEmpty, field.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(field)
        }
        guard values.count == 3, values.contains(where: { $0 > 0 }) else { return nil }
        return values
    }
}

enum FirmwareInspectionError: LocalizedError, Equatable {
    case unknownFormat, wrongDevice, checksum, invalidDigest, digestMismatch, invalidLength
    case unsupportedArchive, invalidRecord(Int), invalidAddress(Int), missingData, invalidStartupImage, unverifiedStartupBase
    case wouldOverwriteStartupBase

    var errorDescription: String? {
        switch self {
        case .unknownFormat: return tr("无法识别固件结构。请选择 V1 升级包、S-record 或 USB 固件镜像。")
        case .wrongDevice: return tr("文件中识别到的型号与所选设备不匹配。")
        case .checksum: return tr("校验和不匹配，文件可能已损坏。")
        case .invalidDigest: return tr("SHA-256 应由 64 个十六进制字符组成。")
        case .digestMismatch: return tr("该文件的 SHA-256 与输入值不匹配。")
        case .invalidLength: return tr("文件为空、截断或超过可检查的大小。")
        case .unsupportedArchive: return tr("V1 升级包应为含一个固件条目的 ZIP，且条目须能通过完整性检查。")
        case .invalidRecord(let line): return tr("S-record 第 \(line) 行的类型、长度或校验和无效。")
        case .invalidAddress(let line): return tr("S-record 第 \(line) 行的地址超出 V1 写入区或与其他记录重叠。")
        case .missingData: return tr("S-record 缺少可验证的数据或结束记录。")
        case .invalidStartupImage: return tr("开机图片的头部、大小或像素格式与所选型号不符。")
        case .unverifiedStartupBase: return tr("请提供与所选型号匹配的 Windows 原版内嵌固件 BIN，供核对开机画面位置。")
        case .wouldOverwriteStartupBase: return tr("请用新文件名保存，以保留原版固件底包。")
        }
    }
}

struct FirmwareInspection {
    let format: String
    let fileSize: Int
    let payloadBytes: Int
    let sha256: String
    let model: OutputModel?
    let version: String?
    let verification: String
    let suppliedDigestMatches: Bool
    let addressRange: ClosedRange<Int>?

    private struct Reference {
        let model: OutputModel
        let version: String
        let startupBaseBytes: Int?
    }

    private static let references: [String: Reference] = [
        "08419eee0cb05281250010072b7bc2af1b6b2bbacedc8d069025f90a5a70dcb9": Reference(model: .v1, version: "2.1.4", startupBaseBytes: nil),
        "2e42a8aa86aed3ebf61050bed5b979a265bf3a52b4d056182d75f7839ecd72fd": Reference(model: .v1, version: "2.1.4", startupBaseBytes: nil),
        "286ea4b7b94c94647945e59a95db6e9c61f9785ebf0b43834bca6acb5ad99aa1": Reference(model: .cc, version: "1.3.2", startupBaseBytes: 205_056),
        "28f548cbe2d5b6dbce313281c63e92bff0ddf0a101aa4b77c9bb636fa1660d32": Reference(model: .pro, version: "1.0.1", startupBaseBytes: 308_672),
        // These versions come from the 3.0.8.0 images' version reply handlers.
        "e78d66ec921b8821a812fb5372894c86f225ca0d8d2db33a29e96d18c0fde274": Reference(model: .cc, version: "1.3.0", startupBaseBytes: 204_608),
        "c86dd4e535fcda2420fb8df9c19a398fc536b1f5f9450cff6f3914d617ab09c3": Reference(model: .pro, version: "1.0.0", startupBaseBytes: 313_152),
    ]

    fileprivate static let maximumBytes = 8 * 1024 * 1024

    static func read(_ url: URL, limit: Int) throws -> Data {
        var current = url
        current.removeAllCachedResourceValues()
        let meta = try current.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard meta.isRegularFile == true, let size = meta.fileSize, size > 0, size <= limit else {
            throw FirmwareInspectionError.invalidLength
        }
        let file = try FileHandle(forReadingFrom: current)
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count == size else {
            throw FirmwareInspectionError.invalidLength
        }
        return bytes
    }

    static func inspect(_ url: URL, target: OutputModel, expectedDigest: String = "") throws -> FirmwareInspection {
        try inspect(read(url, limit: maximumBytes), target: target, expectedDigest: expectedDigest)
    }

    static func prepareUSBUpgrade(_ url: URL, target: OutputModel, expectedDigest: String,
                                  inspectedDigest: String) throws -> USBFirmwareImage {
        guard target.firmwareUSBProduct != nil else { throw FirmwareInspectionError.wrongDevice }
        let (data, inspection) = try validatedUpgradeFile(url, target: target, expectedDigest: expectedDigest, inspectedDigest: inspectedDigest)
        let expected = inspection.version.flatMap { value in
            value.hasPrefix("DFU bcdDevice") ? nil : value
        }
        return USBFirmwareImage(model: target, version: expected, payload: data.prefix(inspection.payloadBytes))
    }

    static func prepareV1Upgrade(_ url: URL, expectedDigest: String, inspectedDigest: String) throws -> V1FirmwareImage {
        let (data, inspection) = try validatedUpgradeFile(url, target: .v1, expectedDigest: expectedDigest, inspectedDigest: inspectedDigest)
        let records = data.starts(with: [0x50, 0x4b, 0x03, 0x04]) ? try FirmwareArchive.srecord(in: data) : data
        return V1FirmwareImage(version: inspection.version, payload: try FirmwareSRecord(records).payload)
    }

    private static func validatedUpgradeFile(_ url: URL, target: OutputModel, expectedDigest: String,
                                             inspectedDigest: String) throws -> (Data, FirmwareInspection) {
        let data = try read(url, limit: maximumBytes)
        let inspection = try inspect(data, target: target, expectedDigest: expectedDigest)
        guard inspection.sha256 == inspectedDigest else { throw FirmwareInspectionError.digestMismatch }
        guard inspection.model == target || inspection.suppliedDigestMatches else { throw FirmwareUpgradeError.unverifiedImage }
        return (data, inspection)
    }

    static func inspect(_ bytes: Data, target: OutputModel, expectedDigest: String = "") throws -> FirmwareInspection {
        let data = Data(bytes)
        guard !data.isEmpty, data.count <= maximumBytes else { throw FirmwareInspectionError.invalidLength }
        let digest = sha256(of: data)
        let expected = expectedDigest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !expected.isEmpty {
            guard expected.utf8.count == 64, expected.utf8.allSatisfy({ hexDigit($0) != nil }) else {
                throw FirmwareInspectionError.invalidDigest
            }
            guard digest == expected else { throw FirmwareInspectionError.digestMismatch }
        }
        let exactReference = references[digest]
        guard exactReference == nil || exactReference?.model == target else { throw FirmwareInspectionError.wrongDevice }

        let isArchive = data.starts(with: [0x50, 0x4b, 0x03, 0x04])
        let textPrefix = data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data
        let startsWithSRecord = textPrefix.first == 0x53
            && (textPrefix.dropFirst().first.map { (0x30...0x39).contains($0) } ?? false)
        if isArchive || startsWithSRecord {
            guard target == .v1 else { throw FirmwareInspectionError.wrongDevice }
            let text = isArchive ? try FirmwareArchive.srecord(in: data) : data
            let image = try FirmwareSRecord(text)
            let reference = exactReference ?? references[sha256(of: text)]
            return FirmwareInspection(format: isArchive ? "ZIP / S-record" : "Motorola S-record", fileSize: data.count,
                                      payloadBytes: image.bytes, sha256: digest, model: reference?.model,
                                      version: reference?.version,
                                      verification: reference == nil ? tr("S-record 校验和与 V1 地址范围有效，来源和版本待核实。") : tr("内容匹配 Windows 原版内嵌固件。"),
                                      suppliedDigestMatches: !expected.isEmpty, addressRange: image.addresses)
        }
        guard target != .v1 else { throw FirmwareInspectionError.unknownFormat }
        let suffix = try DFUSuffix(data)
        if let suffix, suffix.vendor != 0xffff {
            guard suffix.vendor == 0x1209,
                  suffix.product == 0xffff || target.matchesFirmwareProduct(suffix.product) else {
                throw FirmwareInspectionError.wrongDevice
            }
        }
        let payload = data.prefix(data.count - (suffix?.length ?? 0))
        guard payload.count >= 64, !payload.starts(with: "DfuSe".utf8) else { throw FirmwareInspectionError.unknownFormat }
        let vector = payload.littleUInt32(at: 4)
        let stack = payload.littleUInt32(at: 0)
        guard (0x2000_0000..<0x2100_0000).contains(stack), stack.isMultiple(of: 4),
              (0x0800_3001..<0x0a00_0000).contains(vector), vector & 1 == 1,
              UInt64(vector & ~1) - 0x0800_3000 < UInt64(payload.count) else {
            throw FirmwareInspectionError.unknownFormat
        }
        let startup = try recognizeStartupPackage(payload)
        let rawReference = suffix == nil ? exactReference : references[sha256(of: payload)]
        let reference = rawReference ?? startup
        guard reference == nil || reference?.model == target else { throw FirmwareInspectionError.wrongDevice }
        let limit: Int
        switch target {
        case .cc: limit = 225_280 - 12_288 + 33_428
        case .pro: limit = 524_288 - 12_288 + 134_404
        default: limit = maximumBytes
        }
        guard payload.count <= limit else { throw FirmwareInspectionError.invalidLength }
        let identifiedBySuffix = suffix.map { $0.vendor == 0x1209 && target.matchesFirmwareProduct($0.product) } ?? false
        let message: String
        if startup != nil { message = tr("底包匹配 Windows 原版内嵌固件，开机画面区结构有效。") }
        else if reference != nil { message = tr("内容匹配 Windows 原版内嵌固件。") }
        else if suffix != nil { message = tr("DFU 后缀 CRC 有效。后缀信息可用于兼容性检查，固件来源待核实。") }
        else { message = tr("识别到 Cortex-M 镜像结构。裸 BIN 文件的型号、版本和完整性待核实。") }
        return FirmwareInspection(format: suffix == nil ? tr("USB DFU 原始 BIN") : tr("BIN + USB DFU 后缀"), fileSize: data.count,
                                  payloadBytes: payload.count, sha256: digest, model: reference?.model ?? (identifiedBySuffix ? target : nil),
                                  version: reference?.version ?? suffix?.releaseLabel, verification: message,
                                  suppliedDigestMatches: !expected.isEmpty, addressRange: nil)
    }

    private static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func matchesStartupBase(_ data: Data, target: OutputModel) -> Bool {
        guard let reference = references[sha256(of: data)] else { return false }
        return reference.model == target && reference.startupBaseBytes == data.count
    }

    private static func recognizeStartupPackage(_ payload: Data) throws -> Reference? {
        for format in StartupImageFormat.allCases where payload.count == format.slot + 4 || payload.count == format.slot + format.byteCount {
            for (digest, reference) in references where reference.model == format.model {
                guard let length = reference.startupBaseBytes, length <= format.slot,
                      sha256(of: payload.prefix(length)) == digest else { continue }
                guard payload[length..<format.slot].allSatisfy({ $0 == 0xff })
                else { throw FirmwareInspectionError.invalidStartupImage }
                let custom = payload.count > format.slot + 4
                guard custom ? payload[format.slot] == 1 : payload.suffix(4).allSatisfy({ $0 == 0 })
                else { throw FirmwareInspectionError.invalidStartupImage }
                return reference
            }
        }
        return nil
    }
}

private struct DFUSuffix {
    let vendor: UInt16
    let product: UInt16
    let length: Int
    let releaseLabel: String?

    init?(_ data: Data) throws {
        guard data.count >= 16, data.suffix(8).prefix(3).elementsEqual("UFD".utf8) else { return nil }
        let end = data.count
        length = Int(data[end - 5])
        guard length >= 16, length < end else { throw FirmwareInspectionError.invalidLength }
        guard firmwareCRC(data.dropLast(4)) == data.littleUInt32(at: end - 4) else { throw FirmwareInspectionError.checksum }
        vendor = data.littleUInt16(at: end - 12)
        product = data.littleUInt16(at: end - 14)
        let release = data.littleUInt16(at: end - 16)
        releaseLabel = release == 0xffff ? nil : String(format: "DFU bcdDevice 0x%04X", release)
    }
}

private struct FirmwareSRecord {
    let bytes: Int
    let addresses: ClosedRange<Int>
    let payload: Data

    init(_ data: Data) throws {
        guard let string = String(data: data, encoding: .utf8), data.count <= FirmwareArchive.maximumRecordBytes else {
            throw FirmwareInspectionError.unknownFormat
        }
        let base = V1FirmwareImage.baseAddress
        var seen = Array(repeating: false, count: 131_072)
        var image = [UInt8](repeating: 0, count: seen.count)
        var count = 0
        var records = 0
        var lowest = Int.max
        var highest = 0
        var terminated = false
        var declaredCount: Int?
        for (index, line) in string.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let lineNumber = index + 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let input = Array(trimmed.utf8)
            guard !terminated, (10...514).contains(input.count), input[0] == 0x53, input.count.isMultiple(of: 2),
                  let type = hexDigit(input[1]) else { throw FirmwareInspectionError.invalidRecord(lineNumber) }
            var values: [UInt8] = []
            for position in stride(from: 2, to: input.count, by: 2) {
                guard let high = hexDigit(input[position]), let low = hexDigit(input[position + 1]) else {
                    throw FirmwareInspectionError.invalidRecord(lineNumber)
                }
                values.append(high << 4 | low)
            }
            let addressLength: Int
            switch type {
            case 0, 1, 5, 9: addressLength = 2
            case 2, 6, 8: addressLength = 3
            default: throw FirmwareInspectionError.invalidRecord(lineNumber)
            }
            guard values.count >= addressLength + 2, Int(values[0]) == values.count - 1,
                  values.reduce(UInt8(0), &+) == 0xff else { throw FirmwareInspectionError.invalidRecord(lineNumber) }
            let address = values[1...addressLength].reduce(0) { ($0 << 8) | Int($1) }
            let size = values.count - addressLength - 2
            switch type {
            case 1, 2:
                let offset = address - base
                guard size > 0, offset >= 0, offset + size <= seen.count else { throw FirmwareInspectionError.invalidAddress(lineNumber) }
                for byte in offset..<(offset + size) {
                    guard !seen[byte] else { throw FirmwareInspectionError.invalidAddress(lineNumber) }
                    seen[byte] = true
                    image[byte] = values[addressLength + 1 + byte - offset]
                }
                records += 1
                count += size
                lowest = min(lowest, address)
                highest = max(highest, address + size - 1)
            case 5, 6:
                guard size == 0, declaredCount == nil else { throw FirmwareInspectionError.invalidRecord(lineNumber) }
                declaredCount = address
            case 8, 9:
                guard size == 0 else { throw FirmwareInspectionError.invalidRecord(lineNumber) }
                terminated = true
            default: break
            }
        }
        guard count > 0, terminated, declaredCount == nil || declaredCount == records else { throw FirmwareInspectionError.missingData }
        bytes = count
        addresses = lowest...highest
        let page = V1FirmwareImage.pageSize
        let transferBytes = ((highest - base + page) / page) * page
        payload = Data(image.prefix(transferBytes))
    }
}

func hexDigit(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 48...57: return byte - 48
    case 65...70: return byte - 55
    case 97...102: return byte - 87
    default: return nil
    }
}

private let firmwareCRCTable: [UInt32] = (0...255).map { index in
    (0..<8).reduce(UInt32(index)) { crc, _ in (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb8_8320) }
}

// USB DFU stores the uncomplemented remainder. ZIP complements the same remainder.
func firmwareCRC(_ bytes: Data) -> UInt32 {
    bytes.reduce(UInt32.max) { crc, byte in (crc >> 8) ^ firmwareCRCTable[Int((crc ^ UInt32(byte)) & 0xff)] }
}

extension Data {
    func littleUInt16(at index: Int) -> UInt16 {
        UInt16(self[index]) | UInt16(self[index + 1]) << 8
    }

    func littleUInt32(at index: Int) -> UInt32 {
        UInt32(littleUInt16(at: index)) | UInt32(littleUInt16(at: index + 2)) << 16
    }
}
