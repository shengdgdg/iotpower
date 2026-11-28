import Foundation

@MainActor
enum FirmwareUpgradeActivity {
    static var isRunning = false
}

struct USBFirmwareImage {
    let model: OutputModel
    let version: String?
    let payload: Data
}

enum FirmwareUpgradeError: LocalizedError {
    case unverifiedImage

    var errorDescription: String? {
        tr("请使用能识别型号的固件包，或提供来源公布的 SHA-256。")
    }
}

enum USBFirmwareUpgradeError: LocalizedError {
    case unavailable, ambiguous, noBootloader, unsupportedDFU, invalidReply, deviceTimeout
    case deviceStatus(UInt8, UInt8)

    var errorDescription: String? {
        switch self {
        case .unavailable: return tr("所选 USB 仪表已离开该端口，请刷新设备列表。")
        case .ambiguous: return tr("无法唯一识别所选仪表的物理 USB 端口。")
        case .noBootloader: return tr("所选仪表未在同一 USB 端口进入升级模式。")
        case .unsupportedDFU: return tr("仪表未提供可写的标准 USB DFU 接口。")
        case .invalidReply: return tr("仪表返回的 DFU 状态长度或内容无效。")
        case .deviceTimeout: return tr("等待仪表完成当前 DFU 操作超时。")
        case .deviceStatus(let value, let state): return tr("仪表报告 DFU 状态 \(state)，错误码 \(value)。")
        }
    }
}

enum FirmwareProgress: Equatable {
    case preparing, entering, erasing, writing(Int, Int), restarting, readingVersion

    var label: String {
        switch self {
        case .preparing: return tr("正在复核固件和仪表…")
        case .entering: return tr("正在等待仪表进入升级模式…")
        case .erasing: return tr("正在擦除 V1 固件区域…")
        case .writing(let written, let total): return tr("正在写入固件，\(written) / \(total) 字节…")
        case .restarting: return tr("正在等待仪表重启…")
        case .readingVersion: return tr("正在读取重启后的固件版本…")
        }
    }
}

enum FirmwareResult: Equatable {
    case verified(String), restarted(String), wrongVersion(String, String), versionUnread, needsRestart

    static func compare(_ version: String, to expected: String?) -> Self {
        guard let expected else { return .restarted(version) }
        return FirmwareVersionStatus.compare(version, to: expected) == .matching
            ? .verified(version) : .wrongVersion(version, expected)
    }

    var label: String {
        switch self {
        case .verified(let version): return tr("仪表已重启，已确认固件版本 \(version)。")
        case .restarted(let version): return tr("仪表已重启，读回版本为 \(version)。")
        case .wrongVersion(let actual, let expected): return tr("仪表读回版本 \(actual)，与预期版本 \(expected) 不一致。")
        case .versionUnread: return tr("仪表已重启，固件版本尚未读到。")
        case .needsRestart: return tr("固件数据已发送，未检测到仪表返回正常模式。重启仪表后核对版本。")
        }
    }
}

final class FirmwareCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var committed = false

    var canCancel: Bool { lock.withLock { !committed && !cancelled } }

    func cancel() {
        lock.withLock { if !committed { cancelled = true } }
    }

    func check() throws {
        try lock.withLock { if cancelled { throw CancellationError() } }
    }

    func commit() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            committed = true
        }
    }
}

protocol USBFirmwareTransport {
    func devices(for model: OutputModel) throws -> [USBDevice]
    func enter(_ device: USBDevice) throws
    func write(_ payload: Data, to device: USBDevice, beforeWrite: () throws -> Void, progress: (Int) async -> Void) async throws
    func version(of device: USBDevice) throws -> String?
}

enum USBFirmwareUpgrade {
    static func run(_ image: USBFirmwareImage, on selected: USBDevice, transport: USBFirmwareTransport,
                    cancellation: FirmwareCancellation, progress: (FirmwareProgress) async -> Void,
                    pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) }) async throws -> FirmwareResult {
        let model = image.model
        guard let dfuProduct = model.firmwareUSBProduct, model.matchesFirmwareProduct(selected.productID) else {
            throw FirmwareInspectionError.wrongDevice
        }
        guard !selected.portPath.isEmpty else { throw USBFirmwareUpgradeError.ambiguous }
        try cancellation.check()
        let current = try samePort(as: selected, among: transport.devices(for: model))
        guard let current, current.productID == selected.productID, current.address == selected.address else {
            throw USBFirmwareUpgradeError.unavailable
        }

        let bootloader: USBDevice
        if current.productID == dfuProduct {
            bootloader = current
        } else {
            await progress(.entering)
            try cancellation.check()
            do { try transport.enter(current) }
            catch USBError.library(let code) where code == LIBUSB_ERROR_NO_DEVICE.rawValue { }
            guard let found = try await waitFor(dfuProduct, at: selected, model: model, transport: transport,
                                                cancellation: cancellation, attempts: 36, pause: pause) else {
                throw USBFirmwareUpgradeError.noBootloader
            }
            bootloader = found
        }
        try cancellation.check()
        try await transport.write(image.payload, to: bootloader, beforeWrite: cancellation.commit) { written in
            await progress(.writing(written, image.payload.count))
        }
        await progress(.restarting)
        guard let runtime = try await waitFor(dfuProduct - 1, at: selected, model: model, transport: transport,
                                              cancellation: cancellation, attempts: 60, pause: pause) else { return .needsRestart }
        await progress(.readingVersion)
        guard let version = try? transport.version(of: runtime) else { return .versionUnread }
        return .compare(version, to: image.version)
    }

    private static func samePort(as selected: USBDevice, among devices: [USBDevice]) throws -> USBDevice? {
        let matches = devices.filter { $0.bus == selected.bus && $0.portPath == selected.portPath }
        guard matches.count <= 1 else { throw USBFirmwareUpgradeError.ambiguous }
        return matches.first
    }

    private static func waitFor(_ product: UInt16, at selected: USBDevice, model: OutputModel,
                                transport: USBFirmwareTransport, cancellation: FirmwareCancellation,
                                attempts: Int, pause: () async throws -> Void) async throws -> USBDevice? {
        for _ in 0..<attempts {
            try cancellation.check()
            if let candidate = try samePort(as: selected, among: transport.devices(for: model)), candidate.productID == product {
                return candidate
            }
            try await pause()
        }
        return nil
    }
}
