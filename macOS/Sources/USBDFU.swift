import Foundation

struct USBDFUDescriptor {
    let transferSize: Int
    let willDetach: Bool

    init?(_ data: Data) {
        var offset = 0
        while offset + 2 <= data.count {
            let length = Int(data[offset])
            guard length >= 2, offset + length <= data.count else { return nil }
            if data[offset + 1] == 0x21 {
                guard length >= 9 else { return nil }
                let attributes = data[offset + 2]
                let version = UInt16(data[offset + 7]) | UInt16(data[offset + 8]) << 8
                transferSize = Int(data[offset + 5]) | Int(data[offset + 6]) << 8
                willDetach = attributes & 8 != 0
                guard attributes & 1 != 0, transferSize > 0, [0x0100, 0x0101, 0x0110].contains(version) else { return nil }
                return
            }
            offset += length
        }
        return nil
    }
}

enum USBDFURequest: Equatable {
    case status, clearStatus, abort
    case download(UInt16, Data)

    var setup: (type: UInt8, command: UInt8, value: UInt16, length: Int, data: Data) {
        switch self {
        case .status: return (0xa1, 3, 0, 6, Data())
        case .clearStatus: return (0x21, 4, 0, 0, Data())
        case .abort: return (0x21, 6, 0, 0, Data())
        case .download(let block, let data): return (0x21, 1, block, data.count, data)
        }
    }
}

struct USBDFUStatus {
    enum State: UInt8 {
        case appIdle, appDetach, idle, downloadSync, downloadBusy, downloadIdle, manifestSync, manifest, waitReset, uploadIdle, error
    }

    let code: UInt8
    let state: State
    let pollMilliseconds: Int

    init(_ data: Data) throws {
        guard data.count == 6, let state = State(rawValue: data[4]) else { throw USBFirmwareUpgradeError.invalidReply }
        self.state = state
        code = data[0]
        pollMilliseconds = Int(data[1]) | Int(data[2]) << 8 | Int(data[3]) << 16
    }

    func check() throws {
        guard code == 0, state != .error else { throw USBFirmwareUpgradeError.deviceStatus(code, state.rawValue) }
    }
}

protocol USBDFULink {
    var descriptor: USBDFUDescriptor { get }
    func control(_ request: USBDFURequest) throws -> Data
    func reset() throws
}

enum USBDFUDownload {
    static func write(_ image: Data, to link: USBDFULink, beforeWrite: () throws -> Void,
                      progress: (Int) async -> Void) async throws {
        let size = link.descriptor.transferSize
        guard !image.isEmpty, (image.count + size - 1) / size <= Int(UInt16.max) else {
            throw USBFirmwareUpgradeError.unsupportedDFU
        }
        var status = try USBDFUStatus(link.control(.status))
        if status.state == .error || status.code != 0 {
            _ = try link.control(.clearStatus)
            status = try USBDFUStatus(link.control(.status))
        }
        try status.check()
        if status.state == .downloadIdle || status.state == .uploadIdle {
            _ = try link.control(.abort)
            status = try USBDFUStatus(link.control(.status))
            try status.check()
        }
        guard status.state == .idle else { throw USBFirmwareUpgradeError.deviceStatus(status.code, status.state.rawValue) }
        try beforeWrite()
        await progress(0)
        var block: UInt16 = 0
        for offset in stride(from: 0, to: image.count, by: size) {
            let end = min(offset + size, image.count)
            _ = try link.control(.download(block, image.subdata(in: offset..<end)))
            _ = try await poll(link, inProgress: [.downloadSync, .downloadBusy], done: [.downloadIdle], timeout: 20)
            block += 1
            await progress(end)
        }
        _ = try link.control(.download(block, Data()))
        do {
            status = try await poll(link, inProgress: [.manifestSync, .manifest], done: [.idle, .waitReset], timeout: 30)
            if status.state == .idle || !link.descriptor.willDetach { try link.reset() }
        } catch USBError.library(let code) where code == LIBUSB_ERROR_NO_DEVICE.rawValue {
            // The final packet was accepted. The workflow still waits for the runtime PID at the same port.
        }
    }

    private static func poll(_ link: USBDFULink, inProgress: Set<USBDFUStatus.State>, done: Set<USBDFUStatus.State>,
                             timeout: Int) async throws -> USBDFUStatus {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while ContinuousClock.now < deadline {
            let status = try USBDFUStatus(link.control(.status))
            try status.check()
            if done.contains(status.state) { return status }
            guard inProgress.contains(status.state) else { throw USBFirmwareUpgradeError.deviceStatus(status.code, status.state.rawValue) }
            let next = ContinuousClock.now + .milliseconds(max(5, status.pollMilliseconds))
            guard next < deadline else { break }
            try await Task.sleep(until: next, clock: .continuous)
        }
        throw USBFirmwareUpgradeError.deviceTimeout
    }
}
