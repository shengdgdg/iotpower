import Darwin
import Foundation

final class V1FirmwareSerialLink: V1FirmwareLink {
    private let port: SerialPort
    private let descriptor: Int32
    private var buffer = [UInt8](repeating: 0, count: 4096)

    init(port: SerialPort) throws {
        self.port = port
        descriptor = try port.openDevice()
    }

    deinit { close(descriptor) }

    func configure(bootloader: Bool) throws {
        guard iot_configure_serial_mode(descriptor, bootloader ? 1 : 0) == 0 else {
            throw port.serialError(bootloader ? tr("配置 115200 波特率及偶校验") : tr("配置 921600 波特率"), errno)
        }
    }

    func setRTS(_ enabled: Bool) throws {
        guard iot_serial_rts(descriptor, enabled ? 1 : 0) == 0 else {
            throw port.serialError(tr("切换串口 RTS"), errno)
        }
    }

    func send(_ bytes: [UInt8]) throws {
        try port.send(bytes, to: descriptor, operation: tr("发送串口固件命令"), timeoutMilliseconds: 1000)
    }

    func read(timeoutMilliseconds: Int32) throws -> [UInt8] {
        let size = try port.receive(descriptor, into: &buffer, timeoutMilliseconds: timeoutMilliseconds)
        return Array(buffer.prefix(size))
    }
}
