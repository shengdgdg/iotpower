import Foundation

struct V1FirmwareUpgradeTests {
    static func run() async throws {
        let payload = Data((0..<256).map(UInt8.init))
        let image = V1FirmwareImage(version: "2.1.4", payload: payload)
        let fixture = Fixture()
        var stages: [FirmwareProgress] = []
        let token = FirmwareCancellation()
        let result = try await V1FirmwareUpgrade.run(image, over: fixture, recovery: false,
                                                      cancellation: token, progress: { stages.append($0) }, pause: { _ in })
        precondition(result == .verified("2.1.4") && !token.canCancel)
        precondition(fixture.modes == [false, true, false])
        precondition(fixture.rts == [true, false, true, false])
        precondition(fixture.sent == [
            [0xaa, 0x55, 0, 5, 0x0d, 0x0a], [0x7f], [0x43, 0xbc],
            [0x3f] + Array(0...63) + [0x3f],
            [0x31, 0xce], [0, 0, 0x80, 0, 0x80], [0x7f] + Array(payload.prefix(128)) + [0x7f],
            [0x31, 0xce], [0, 0, 0x80, 0x80, 0], [0x7f] + Array(payload.suffix(128)) + [0x7f],
            [0x21, 0xde], [0, 0, 0x90, 0, 0x90], SerialDecoder.versionRequest
        ])
        precondition(stages == [.entering, .erasing, .writing(0, 256), .writing(128, 256), .writing(256, 256), .restarting, .readingVersion])

        let quiet = Fixture()
        quiet.normalAcknowledgement = false
        do {
            _ = try await V1FirmwareUpgrade.run(image, over: quiet, recovery: false, cancellation: .init(), progress: { _ in }, pause: { _ in })
            preconditionFailure("normal update continued without a reply")
        } catch V1FirmwareUpgradeError.runtimeRequest {
            precondition(quiet.modes == [false] && quiet.rts.isEmpty && quiet.sent.count == 10)
        }
        let recovered = try await V1FirmwareUpgrade.run(image, over: quiet, recovery: true, cancellation: .init(), progress: { _ in }, pause: { _ in })
        precondition(recovered == .verified("2.1.4") && quiet.sent.filter { $0 == SerialDecoder.firmwareUpdateRequest }.count == 20)

        let cancelled = Fixture()
        let prepare = FirmwareCancellation()
        cancelled.onCommand = { if $0 == [0x43, 0xbc] { prepare.cancel() } }
        do {
            _ = try await V1FirmwareUpgrade.run(image, over: cancelled, recovery: false,
                                                cancellation: prepare, progress: { _ in }, pause: { _ in })
            preconditionFailure("erase started after cancellation")
        } catch is CancellationError {
            precondition(cancelled.sent.last == [0x43, 0xbc] && !cancelled.sent.contains { $0.count == 66 })
        }

        let failed = Fixture()
        failed.rejectFirstPage = true
        do {
            _ = try await V1FirmwareUpgrade.run(image, over: failed, recovery: false, cancellation: .init(), progress: { _ in }, pause: { _ in })
            preconditionFailure("a rejected page was treated as written")
        } catch V1FirmwareUpgradeError.write(let address) {
            precondition(address == 0x8000 && failed.sent.filter { $0.count == 130 }.count == 1)
        }

        let silent = Fixture()
        silent.version = nil
        let unconfirmed = try await V1FirmwareUpgrade.run(image, over: silent, recovery: false,
                                                           cancellation: .init(), progress: { _ in }, pause: { _ in })
        precondition(unconfirmed == .needsRestart && silent.sent.filter { $0 == SerialDecoder.versionRequest }.count == 5)
        print("PASS: V1 IAP runtime reply, baud modes, RTS, erase, page/address XOR, recovery, cancellation, NACK and restart verification")
    }

    private final class Fixture: V1FirmwareLink {
        var sent: [[UInt8]] = []
        var modes: [Bool] = []
        var rts: [Bool] = []
        var normalAcknowledgement = true
        var rejectFirstPage = false
        var version: String? = "2.1.4"
        var onCommand: (([UInt8]) -> Void)?
        private var replies: [[UInt8]] = []

        func configure(bootloader: Bool) throws {
            modes.append(bootloader)
            replies.removeAll()
        }

        func setRTS(_ enabled: Bool) throws { rts.append(enabled) }

        func send(_ bytes: [UInt8]) throws {
            sent.append(bytes)
            onCommand?(bytes)
            if modes.last == true {
                replies.append([rejectFirstPage && bytes.count == 130 ? 0x1f : 0x79])
            } else if bytes == SerialDecoder.firmwareUpdateRequest, normalAcknowledgement {
                queueFrame([5, 1, 0, 0, 0, 0, 0, 0, 0])
            } else if bytes == SerialDecoder.versionRequest, let version {
                queueFrame([3, 1, 0] + Array(version.utf8) + [0])
            }
        }

        func read(timeoutMilliseconds: Int32) throws -> [UInt8] { replies.isEmpty ? [] : replies.removeFirst() }

        private func queueFrame(_ payload: [UInt8]) {
            let frame = [0x55, 0xaa, UInt8(payload.count - 3)] + payload + Array(repeating: 0, count: 67 - payload.count) + [0x0d, 0x0a]
            replies.append(Array(frame.prefix(35)))
            replies.append(Array(frame.dropFirst(35)))
        }
    }
}
