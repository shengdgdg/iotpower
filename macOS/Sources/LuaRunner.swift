import CryptoKit
import Darwin
import Foundation

struct LuaRequest {
    let operation: String
    let fields: [String]
    let plotData: URL?

    fileprivate init?(line: String, plotData: URL) {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == "\u{001e}IOTPower" else { return nil }
        var fields: [String] = []
        for field in parts.dropFirst(2) {
            guard let value = Self.decode(field) else { return nil }
            fields.append(value)
        }
        self.operation = String(parts[1])
        self.fields = fields
        self.plotData = operation == "plot" ? plotData : nil
    }

    subscript(index: Int) -> String {
        fields.indices.contains(index) ? fields[index] : ""
    }

    fileprivate static func encodedReply(_ value: String?) -> Data {
        guard let value else { return Data("-\n".utf8) }
        let digits = Array("0123456789abcdef".utf8)
        var buffer = Data(capacity: value.utf8.count * 2 + 1)
        for byte in value.utf8 {
            buffer.append(digits[Int(byte >> 4)])
            buffer.append(digits[Int(byte & 15)])
        }
        buffer.append(10)
        return buffer
    }

    private static func decode(_ text: Substring) -> String? {
        let bytes = Array(text.utf8)
        guard bytes.count.isMultiple(of: 2) else { return nil }
        func value(_ digit: UInt8) -> UInt8? {
            if (48...57).contains(digit) { return digit - 48 }
            if (97...102).contains(digit) { return digit - 87 }
            return nil
        }
        var result = Data(capacity: bytes.count / 2)
        for index in stride(from: 0, to: bytes.count, by: 2) {
            guard let first = value(bytes[index]), let second = value(bytes[index + 1]) else { return nil }
            result.append(first << 4 | second)
        }
        return String(data: result, encoding: .utf8)
    }
}

struct LuaResources {
    let executable: URL
    let scripts: URL

    static func bundled(_ bundle: Bundle = .main) throws -> LuaResources {
        guard let resources = bundle.resourceURL else { throw LuaRunnerError.missingRuntime }
        let executable = bundle.bundleURL.appendingPathComponent("Contents/Helpers/IOTPowerLua")
        let scripts = resources.appendingPathComponent("Lua", isDirectory: true)
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.fileExists(atPath: scripts.appendingPathComponent("bootstrap.lua").path)
        else { throw LuaRunnerError.missingRuntime }
        return LuaResources(executable: executable, scripts: scripts)
    }

    func installExamples(in library: URL) throws {
        let legacyCalibrationDigest = "f1e92c51ecf23be579638a91d76b82d4167b13e38963b737a5698a7b8cddb925"
        let fileManager = FileManager.default
        for name in ["示例.lua", "CC 校准预览.lua", "CC 资源上报.lua"] {
            let bundled = scripts.appendingPathComponent(name)
            let destination = library.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: destination.path) {
                try fileManager.copyItem(at: bundled, to: destination)
            } else if name == "CC 校准预览.lua", let installed = try? Data(contentsOf: destination),
                      SHA256.hash(data: installed).map({ String(format: "%02x", $0) }).joined() == legacyCalibrationDigest {
                try Data(contentsOf: bundled).write(to: destination, options: .atomic)
            }
        }
    }
}

enum LuaRunResult: Equatable {
    case finished
    case stopped
    case failed(String)
}

enum LuaRunnerError: LocalizedError {
    case missingRuntime, oversizedRequest

    var errorDescription: String? {
        switch self {
        case .missingRuntime: return tr("应用包缺少 Lua 运行时。")
        case .oversizedRequest: return tr("脚本的一行输出或请求过大。")
        }
    }
}

final class LuaRunner: @unchecked Sendable {
    private let lock = NSLock()
    private let readHostMonitor: @Sendable () async throws -> HostMonitorSnapshot
    private var child: Process?
    private var stopRequested = false

    private var isStopRequested: Bool { lock.withLock { stopRequested } }

    init(readHostMonitor: @escaping @Sendable () async throws -> HostMonitorSnapshot = { try await HostMonitorSnapshot.read() }) {
        self.readHostMonitor = readHostMonitor
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopRequested = true
        if let child, child.isRunning {
            kill(child.processIdentifier, SIGKILL)
        }
    }

    private func launch(_ process: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopRequested else { return false }
        try process.run()
        child = process
        return true
    }

    private func clearProcess() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        child = nil
        return stopRequested
    }

    func run(
        script: String, file: URL, resources: LuaResources, modules: URL, replay: Recording? = nil,
        outputModel: OutputModel = .pro, instrument: LuaInstrumentSession? = nil,
        onLog: @MainActor (String) -> Void, onRequest: @MainActor (LuaRequest) async -> String?
    ) async -> LuaRunResult {
        do {
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: scratch) }

            let source = scratch.appendingPathComponent("source.lua")
            try script.write(to: source, atomically: true, encoding: .utf8)
            let plotData = source.appendingPathExtension("plot")
            let replayFile = scratch.appendingPathComponent("replay.bin")
            if let replay, instrument == nil { try Self.writeReplay(replay, to: replayFile) }

            let process = Process()
            let output = Pipe()
            let input = Pipe()
            process.executableURL = resources.executable
            process.arguments = [
                resources.scripts.appendingPathComponent("bootstrap.lua").path,
                resources.scripts.appendingPathComponent("sys.lua").path,
                source.path, file.deletingLastPathComponent().path, modules.path,
                replay == nil || instrument != nil ? "" : replayFile.path, file.lastPathComponent
            ]
            if instrument != nil { process.arguments?.append("instrument") }
            process.currentDirectoryURL = file.deletingLastPathComponent()
            process.standardOutput = output
            process.standardError = output
            process.standardInput = input
            let termination = AsyncStream<(Process.TerminationReason, Int32)> { continuation in
                process.terminationHandler = { process in
                    continuation.yield((process.terminationReason, process.terminationStatus))
                    continuation.finish()
                }
            }
            guard try launch(process) else { return .stopped }
            defer {
                if process.isRunning { process.terminate() }
                _ = clearProcess()
                try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close()
            }
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }

            var pending = Data()
            var logs = Data()
            var device = SimulatedOutputDevice(model: outputModel, pps: outputModel == .cc ? .simulated : nil)
            let descriptor = output.fileHandleForReading.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 16_384)
            while true {
                // The helper may wait for a reply after writing a single short request.
                let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                pending.append(contentsOf: buffer[..<count])
                var offset = pending.startIndex
                while let newline = pending[offset...].firstIndex(of: 10) {
                    let lineBytes = pending[offset..<newline]
                    let line = String(decoding: lineBytes, as: UTF8.self)
                    offset = pending.index(after: newline)
                    if let request = LuaRequest(line: line, plotData: plotData) {
                        if !logs.isEmpty {
                            await onLog(String(decoding: logs, as: UTF8.self))
                            logs.removeAll(keepingCapacity: true)
                        }
                        let reply: String?
                        if request.operation == "getHostMonitorData" {
                            reply = request.fields.isEmpty && !isStopRequested ? (try? await readHostMonitor())?.scriptFields : nil
                            if isStopRequested { return .stopped }
                        } else if let instrument, ["getDevice", "getCV", "getPower", "setDevice", "sendMonitorData", "playCCBuzzer"].contains(request.operation) {
                            reply = await instrument.handle(request, isCancelled: { [weak self] in self?.isStopRequested ?? true })
                        } else if request.operation == "setDevice", !isStopRequested {
                            reply = Self.applyOutput(request, to: &device)
                        } else {
                            reply = await onRequest(request)
                        }
                        try input.fileHandleForWriting.write(contentsOf: LuaRequest.encodedReply(reply))
                    } else {
                        logs.append(contentsOf: lineBytes)
                        logs.append(10)
                    }
                }
                if offset != pending.startIndex { pending.removeSubrange(pending.startIndex..<offset) }
                if pending.count > 8 * 1024 * 1024 { throw LuaRunnerError.oversizedRequest }
                if !logs.isEmpty {
                    await onLog(String(decoding: logs, as: UTF8.self))
                    logs.removeAll(keepingCapacity: true)
                }
            }
            if !pending.isEmpty { await onLog(String(decoding: pending, as: UTF8.self)) }
            var exit = termination.makeAsyncIterator()
            guard let (reason, status) = await exit.next(), !clearProcess() else { return .stopped }
            return reason == .exit && status == 0 ? .finished : .failed(tr("Lua 退出码 \(status)"))
        } catch {
            return clearProcess() ? .stopped : .failed(error.localizedDescription)
        }
    }

    private static func applyOutput(_ request: LuaRequest, to device: inout SimulatedOutputDevice) -> String? {
        guard let current = Double(request[0]), let voltage = Double(request[1]),
              let state = try? device.set(current: current, voltage: voltage, enabled: request[2] == "true")
        else { return nil }
        return LuaInstrumentSession.encode(state)
    }

    private static func writeReplay(_ recording: Recording, to url: URL) throws {
        try recording.writeAtomically(to: url) { file in
            guard let first = recording.readings.first else { return }
            var totals = BlockTotals()
            var buffer = Data()
            try recording.forEachSampleBlock { block in
                totals.append(block)
                buffer.appendLE((block.time - first.time).bitPattern)
                buffer.appendLE(block.current.bitPattern)
                buffer.appendLE(block.voltage.bitPattern)
                buffer.appendLE(totals.energy.bitPattern)
                if buffer.count >= 64 * 1024 {
                    try file.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            try file.write(contentsOf: buffer)
        }
    }
}
