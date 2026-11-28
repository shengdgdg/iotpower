import Foundation

struct V1FirmwareImage {
    static let baseAddress = 0x8000
    static let pageSize = 128
    let version: String?
    let payload: Data
}

enum V1FirmwareUpgradeError: LocalizedError {
    case runtimeRequest, bootloader, erase, write(Int)

    var errorDescription: String? {
        switch self {
        case .runtimeRequest: return tr("V1 未确认进入固件升级模式的请求。")
        case .bootloader: return tr("未收到 V1 引导器应答。")
        case .erase: return tr("V1 引导器未确认擦除。")
        case .write(let address): return tr("V1 引导器未确认地址 \(String(format: "0x%X", address)) 的写入。")
        }
    }
}

protocol V1FirmwareLink {
    func configure(bootloader: Bool) throws
    func setRTS(_ enabled: Bool) throws
    func send(_ bytes: [UInt8]) throws
    func read(timeoutMilliseconds: Int32) throws -> [UInt8]
}

enum V1FirmwareUpgrade {
    static func run(_ image: V1FirmwareImage, over link: V1FirmwareLink, recovery: Bool,
                    cancellation: FirmwareCancellation, progress: (FirmwareProgress) async -> Void,
                    pause: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws -> FirmwareResult {
        guard !image.payload.isEmpty, image.payload.count.isMultiple(of: V1FirmwareImage.pageSize),
              image.payload.count <= 131_072 else { throw FirmwareInspectionError.invalidLength }
        await progress(.entering)
        try cancellation.check()
        try link.configure(bootloader: false)
        var decoder = SerialDecoder()
        for _ in 0..<10 {
            try cancellation.check()
            try link.send(SerialDecoder.firmwareUpdateRequest)
            if try readFrame(from: link, decoder: &decoder, wait: 200, matching: { $0.updateReplyRevision > 0 }) { break }
        }
        guard decoder.updateReplyRevision > 0 || recovery else { throw V1FirmwareUpgradeError.runtimeRequest }
        try cancellation.check()
        try link.configure(bootloader: true)
        var synchronized = false
        for _ in 0..<5 {
            try cancellation.check()
            try await pulseRTS(link, pause: pause)
            for _ in 0..<10 {
                try cancellation.check()
                if try acknowledged([0x7f], over: link, wait: 50) { synchronized = true; break }
            }
            if synchronized { break }
        }
        guard synchronized else { throw V1FirmwareUpgradeError.bootloader }
        try await pause(.seconds(1))
        try cancellation.check()
        guard try acknowledged([0x43, 0xbc], over: link, wait: 50) else { throw V1FirmwareUpgradeError.erase }

        try cancellation.commit()
        await progress(.erasing)
        guard try acknowledged(checksummed([0x3f] + Array(0...63)), over: link, wait: 5000) else {
            throw V1FirmwareUpgradeError.erase
        }
        let pageSize = V1FirmwareImage.pageSize
        let total = image.payload.count
        await progress(.writing(0, total))
        for offset in stride(from: 0, to: total, by: pageSize) {
            let address = V1FirmwareImage.baseAddress + offset
            let page = image.payload[offset..<(offset + pageSize)]
            guard try acknowledged([0x31, 0xce], over: link, wait: 50),
                  try acknowledged(addressFrame(address), over: link, wait: 50),
                  try acknowledged(checksummed([0x7f] + page), over: link, wait: 500) else {
                throw V1FirmwareUpgradeError.write(address)
            }
            await progress(.writing(offset + pageSize, total))
        }

        await progress(.restarting)
        if (try? acknowledged([0x21, 0xde], over: link, wait: 100)) == true,
           (try? acknowledged(addressFrame(0x9000), over: link, wait: 100)) == true {
            try? await pulseRTS(link, pause: pause)
        }
        try await pause(.milliseconds(450))
        await progress(.readingVersion)
        guard let version = try? readRuntimeVersion(link) else { return .needsRestart }
        return .compare(version, to: image.version)
    }

    private static func addressFrame(_ address: Int) -> [UInt8] {
        checksummed([0, UInt8(truncatingIfNeeded: address >> 16),
                      UInt8(truncatingIfNeeded: address >> 8), UInt8(truncatingIfNeeded: address)])
    }

    private static func checksummed(_ bytes: [UInt8]) -> [UInt8] { bytes + [bytes.reduce(0, ^)] }

    private static func pulseRTS(_ link: V1FirmwareLink, pause: (Duration) async throws -> Void) async throws {
        try link.setRTS(true)
        do { try await pause(.milliseconds(5)) }
        catch {
            try? link.setRTS(false)
            throw error
        }
        try link.setRTS(false)
    }

    private static func acknowledged(_ command: [UInt8], over link: V1FirmwareLink, wait: Int) throws -> Bool {
        try link.send(command)
        let deadline = ProcessInfo.processInfo.systemUptime + Double(wait) / 1000
        while let remaining = remainingMilliseconds(until: deadline) {
            let bytes = try link.read(timeoutMilliseconds: remaining)
            if bytes.isEmpty { return false }
            if bytes.count < 5, let reply = bytes.first(where: { $0 == 0x79 || $0 == 0x1f }) { return reply == 0x79 }
        }
        return false
    }

    private static func readFrame(from link: V1FirmwareLink, decoder: inout SerialDecoder, wait: Int,
                                  matching matches: (SerialDecoder) -> Bool) throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(wait) / 1000
        while let remaining = remainingMilliseconds(until: deadline) {
            let data = try link.read(timeoutMilliseconds: remaining)
            if data.isEmpty { return false }
            _ = decoder.receive(data[...])
            if matches(decoder) { return true }
        }
        return false
    }

    private static func remainingMilliseconds(until deadline: Double) -> Int32? {
        let seconds = deadline - ProcessInfo.processInfo.systemUptime
        return seconds > 0 ? Int32(ceil(seconds * 1000)) : nil
    }

    private static func readRuntimeVersion(_ link: V1FirmwareLink) throws -> String? {
        try link.configure(bootloader: false)
        var decoder = SerialDecoder()
        for _ in 0..<5 {
            try link.send(SerialDecoder.versionRequest)
            if try readFrame(from: link, decoder: &decoder, wait: 500, matching: { $0.firmwareVersion != nil }) {
                return decoder.firmwareVersion
            }
        }
        return nil
    }
}
