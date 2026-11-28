import Foundation

enum IOTPowerCLI {
    private static let maxSeconds = Int(Double(Recording.maxReadings) * Recording.sampleInterval) - 1
    private static let usage = """
    IOTPower 命令行采集

      IOTPower --cli list
      IOTPower --cli capture [--device ID | --tcp HOST[:PORT]] [--seconds N] [--csv PATH]
      IOTPower --cli --help

    list 列出 USB 仪表和兼容串口。只有一个仪表时，capture 会自动选择。
    --seconds 从首次收到采样起计时，默认 3 秒，最长 \(maxSeconds) 秒。
    --csv 将逐点电压、电流和功率保存到新文件。终端结果为 JSON。
    """

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments.isEmpty || arguments == ["--help"] || arguments == ["help"] {
            print(usage)
            return 0
        }
        do {
            switch arguments[0] {
            case "list" where arguments.count == 1:
                try writeJSON(attachedSources().map(\.instrument))
                return 0
            case "capture":
                let options = try Options(arguments.dropFirst())
                let source = try source(for: options)
                return try await capture(source, options: options)
            default:
                throw Failure(message: "未知命令或参数。请运行 IOTPower --cli --help。")
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            return 1
        }
    }

    private struct Options {
        var deviceID: String?
        var tcpAddress: String?
        var seconds = 3.0
        var csv: URL?

        init(_ arguments: ArraySlice<String>) throws {
            var input = arguments.makeIterator()
            var seen = Set<String>()
            while let option = input.next() {
                guard seen.insert(option).inserted, let value = input.next(), !value.isEmpty,
                      !value.hasPrefix("--") else { throw Failure(message: "参数重复或缺少值：\(option)") }
                switch option {
                case "--device": deviceID = value
                case "--tcp": tcpAddress = value
                case "--seconds":
                    guard let duration = Double(value), duration > 0, duration <= Double(maxSeconds) else {
                        throw Failure(message: "采集秒数必须大于 0 且不超过 \(maxSeconds)。")
                    }
                    seconds = duration
                case "--csv":
                    let destination = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
                    guard !FileManager.default.fileExists(atPath: destination.path) else {
                        throw Failure(message: "CSV 文件已存在，请指定新的路径：\(destination.path)")
                    }
                    csv = destination
                default: throw Failure(message: "未知参数：\(option)")
                }
            }
            guard deviceID == nil || tcpAddress == nil else {
                throw Failure(message: "--device 与 --tcp 只能选一个。")
            }
        }
    }

    private struct Instrument: Encodable {
        let id: String
        let name: String
        let transport: String
    }

    private enum Source {
        case usb(USBDevice), serial(SerialPort), tcp(TCPEndpoint)

        var instrument: Instrument {
            switch self {
            case .usb(let device): return Instrument(id: "usb:\(device.id)", name: device.productName, transport: "usb")
            case .serial(let port): return Instrument(id: port.path, name: "IoT Power V1", transport: "serial")
            case .tcp(let endpoint): return Instrument(id: endpoint.title, name: endpoint.title, transport: "tcp")
            }
        }

        func capture(_ options: CaptureOptions, onUpdate: @MainActor (CaptureUpdate) -> Void) async -> CaptureResult {
            switch self {
            case .usb(let device): return await device.capture(options: options, onUpdate: onUpdate)
            case .serial(let port): return await port.capture(options: options, onUpdate: onUpdate)
            case .tcp(let endpoint): return await endpoint.capture(options: options, onUpdate: onUpdate)
            }
        }
    }

    private static func attachedSources() throws -> [Source] {
        try USBDevice.available().map(Source.usb) + SerialPort.available().map(Source.serial)
    }

    private static func source(for options: Options) throws -> Source {
        if let address = options.tcpAddress { return .tcp(try TCPEndpoint(address)) }
        let sources = try attachedSources()
        if let id = options.deviceID {
            guard let selected = sources.first(where: { $0.instrument.id == id }) else {
                throw Failure(message: "找不到仪表 \(id)。请先运行 IOTPower --cli list。")
            }
            return selected
        }
        guard !sources.isEmpty else { throw Failure(message: "未找到兼容仪表，请检查数据线和仪表的 PC 口。") }
        guard sources.count == 1 else { throw Failure(message: "发现多个仪表，请用 --device 指定 list 返回的 ID。") }
        return sources[0]
    }

    private struct Summary: Encodable {
        let instrument: Instrument
        let firmware: String?
        let samples: Int
        let droppedFrames: UInt64
        let spanSeconds: Double
        let meanVoltageV: Double
        let meanCurrentMA: Double
        let meanPowerMW: Double
        let csv: String?
        let issue: String?
    }

    @MainActor
    private static func capture(_ source: Source, options: Options) async throws -> Int32 {
        let (updates, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let captureOptions = CaptureOptions(segmentDuration: 30, cache: .memory, memoryAutoSave: false)
        let sampleTask = Task.detached {
            await source.capture(captureOptions) { _ in continuation.yield(()) }
        }
        let timer = Task {
            for await _ in updates {
                do { try await Task.sleep(for: .seconds(options.seconds)) }
                catch { return }
                sampleTask.cancel()
                return
            }
        }
        let result = await sampleTask.value
        continuation.finish()
        timer.cancel()
        guard let recording = result.recording, let first = recording.readings.first, let last = recording.readings.last else {
            throw Failure(message: result.issue ?? "没有收到有效采样。")
        }
        if let csv = options.csv {
            let temporary = csv.deletingLastPathComponent().appendingPathComponent(".iotpower-\(UUID().uuidString).csv")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try recording.writeCSV(to: temporary)
            try FileManager.default.moveItem(at: temporary, to: csv)
        }
        let count = Double(recording.readings.count)
        let voltage = recording.readings.reduce(0.0) { $0 + $1.voltage / count }
        let current = recording.readings.reduce(0.0) { $0 + $1.current / count }
        let power = recording.readings.reduce(0.0) { $0 + $1.power / count }
        try writeJSON(Summary(instrument: source.instrument, firmware: result.firmwareVersion, samples: result.sampleCount,
                              droppedFrames: result.droppedFrames, spanSeconds: last.time - first.time,
                              meanVoltageV: voltage, meanCurrentMA: current, meanPowerMW: power,
                              csv: options.csv?.path, issue: result.issue))
        return result.issue == nil ? 0 : 1
    }

    private static func writeJSON(_ result: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(result), as: UTF8.self))
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
