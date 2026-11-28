import Foundation
import Network

struct TCPEndpoint: Equatable {
    let host: String
    let port: UInt16

    var title: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    init(_ address: String) throws {
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var hostname: String
        var portText: Substring?
        if input.first == "[" {
            guard let bracket = input.firstIndex(of: "]") else { throw TCPError.invalidAddress }
            hostname = String(input[input.index(after: input.startIndex)..<bracket])
            let tail = input[input.index(after: bracket)...]
            if !tail.isEmpty {
                guard tail.first == ":" else { throw TCPError.invalidAddress }
                portText = tail.dropFirst()
            }
            guard IPv6Address(hostname) != nil else { throw TCPError.invalidAddress }
        } else if !input.isEmpty, input.utf8.allSatisfy({ (48...57).contains($0) }) {
            hostname = "127.0.0.1"
            portText = input[...]
        } else if IPv6Address(input) != nil {
            hostname = input
        } else {
            let fields = input.split(separator: ":", omittingEmptySubsequences: false)
            guard let first = fields.first, !first.isEmpty, fields.count <= 2,
                  first.utf8.allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46
                  }) else { throw TCPError.invalidAddress }
            hostname = String(first)
            if fields.count == 2 { portText = fields[1] }
        }
        let port = portText.map { UInt16($0) } ?? .some(23_365)
        guard let port, port != 0 else { throw TCPError.invalidAddress }
        host = hostname
        self.port = port
    }

    func capture(options: CaptureOptions, directory: URL? = nil, control: CaptureControl = CaptureControl(),
                 onReady: @MainActor () -> Void = {},
                 onUpdate: @MainActor (CaptureUpdate) -> Void) async -> CaptureResult {
        do {
            let collector = try CaptureCollector(name: title, options: options, directory: directory, control: control)
            let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let received = TCPByteStream(connection: connection)
            defer { connection.cancel() }
            var decoder = TCPDecoder()
            var connected = false
            do {
                for try await event in received.stream {
                    try Task.checkCancellation()
                    guard case .data(let bytes, let endOfStream) = event else {
                        connected = true
                        await onReady()
                        received.receiveNext(resetTimeout: true)
                        continue
                    }
                    let samples = decoder.receive(bytes, endOfStream: endOfStream)
                    if !samples.isEmpty, try await collector.append(samples, dropped: decoder.skippedFrames, onUpdate: onUpdate) { break }
                    received.receiveNext(resetTimeout: !samples.isEmpty)
                }
                if !collector.hasReceivedSamples, !Task.isCancelled { throw TCPError.noSamples }
            } catch TCPError.timedOut where connected {
                let error: TCPError = collector.hasReceivedSamples ? .streamInterrupted : .noSamples
                return collector.finish(dropped: decoder.skippedFrames, error: error)
            } catch {
                return collector.finish(dropped: decoder.skippedFrames, error: error)
            }
            return collector.finish(dropped: decoder.skippedFrames, error: nil)
        } catch {
            return CaptureResult(recording: nil, droppedFrames: 0,
                                 issue: Task.isCancelled ? nil : error.localizedDescription,
                                 errorCode: Task.isCancelled ? nil : CaptureDiagnostics.code(error),
                                 stopReason: control.finishCapture())
        }
    }
}

struct TCPDecoder {
    private static let pointCount = 80
    private static let channelBytes = pointCount * 8
    private static let payloadBytes = channelBytes * 2 + 4
    private static let lz4Magic: [UInt8] = [0x04, 0x22, 0x4D, 0x18]

    private var buffer = Data()
    private var lastTimestamp: UInt32?
    private var sourceElapsedMicros: UInt64 = 0
    private var elapsedMicros: UInt64 = 0
    private(set) var skippedFrames: UInt64 = 0

    mutating func receive(_ bytes: Data, endOfStream: Bool = false) -> [Reading] {
        buffer.append(bytes)
        var output: [Reading] = []
        var cursor = 0
        while cursor + 4 <= buffer.count {
            guard buffer[cursor] == 0x99 else { cursor += 1; continue }
            let length = Int(buffer[cursor + 1]) << 8 | Int(buffer[cursor + 2])
            let kind = buffer[cursor + 3]
            let plausible = (kind == 1 && length == Self.payloadBytes + 5)
                || (kind == 2 && (12...8192).contains(length))
            guard plausible else { cursor += 1; continue }
            let bodyStart = cursor + 4
            if kind == 2 {
                let prefixEnd = min(buffer.count, bodyStart + Self.lz4Magic.count)
                guard Self.lz4Magic.starts(with: buffer[bodyStart..<prefixEnd]) else { cursor += 1; continue }
            }
            let end = cursor + length
            if end > buffer.count {
                guard endOfStream else { break }
                cursor += 1
                continue
            }
            guard buffer[end - 1] == 0x33 else { cursor += 1; continue }
            let body = buffer.subdata(in: bodyStart..<(end - 1))
            guard let payload = kind == 1 ? body : try? Recording.decompress(body, limit: Self.payloadBytes) else {
                cursor += 1
                continue
            }
            if payload.count == Self.payloadBytes { output += decode(payload) }
            cursor = end
        }
        if endOfStream {
            buffer.removeAll()
        } else if cursor > 0 {
            buffer = buffer.subdata(in: cursor..<buffer.count)
        }
        return output
    }

    private mutating func decode(_ payload: Data) -> [Reading] {
        payload.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let timestamp = bytes.loadUnaligned(fromByteOffset: Self.channelBytes * 2, as: UInt32.self).bigEndian
            let frameMicros: UInt32 = 8_000
            var sourceElapsed = sourceElapsedMicros
            var elapsed = elapsedMicros
            var skipped: UInt64 = 0
            if let lastTimestamp {
                let difference = timestamp &- lastTimestamp
                guard (1...(UInt32.max / 2)).contains(difference) else { return [] }
                sourceElapsed += UInt64(difference)
                // Keep blocks disjoint without shifting the source clock when one arrives early.
                elapsed = max(sourceElapsed, elapsedMicros + UInt64(frameMicros))
                skipped = UInt64(max(1, difference / frameMicros) - 1)
            }
            let start = Double(elapsed) / 1_000_000
            var readings: [Reading] = []
            readings.reserveCapacity(Self.pointCount)
            for index in 0..<Self.pointCount {
                let voltageBits = bytes.loadUnaligned(fromByteOffset: index * 8, as: UInt64.self).bigEndian
                let currentBits = bytes.loadUnaligned(fromByteOffset: Self.channelBytes + index * 8, as: UInt64.self).bigEndian
                let voltage = Double(bitPattern: voltageBits)
                let current = Double(bitPattern: currentBits)
                guard voltage.isFinite, current.isFinite, (voltage * current).isFinite else { return [] }
                readings.append(Reading(time: start + Double(index) * Recording.sampleInterval,
                                        voltage: voltage, current: current))
            }
            sourceElapsedMicros = sourceElapsed
            elapsedMicros = elapsed
            skippedFrames += skipped
            lastTimestamp = timestamp
            return readings
        }
    }
}

private final class TCPByteStream {
    enum Event {
        case connected
        case data(Data, endOfStream: Bool)
    }
    let stream: AsyncThrowingStream<Event, Error>
    private let connection: NWConnection
    private let continuation: AsyncThrowingStream<Event, Error>.Continuation
    private let queue = DispatchQueue(label: "IOTPower TCP")
    private let timeout: DispatchSourceTimer
    private var connected = false
    private var finished = false
    private var sampleDeadline = DispatchTime.distantFuture

    init(connection: NWConnection) {
        self.connection = connection
        timeout = DispatchSource.makeTimerSource(queue: queue)
        let (stream, continuation) = AsyncThrowingStream<Event, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        self.stream = stream
        self.continuation = continuation
        continuation.onTermination = { _ in connection.cancel() }
        timeout.setEventHandler { [weak self] in self?.finish(throwing: TCPError.timedOut) }
        timeout.schedule(deadline: .now() + 7)
        timeout.resume()

        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !finished else { return }
            switch state {
            case .ready where !connected:
                connected = true
                timeout.schedule(deadline: .distantFuture)
                continuation.yield(.connected)
            case .failed(let error):
                finish(throwing: error)
            case .cancelled:
                finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    deinit {
        timeout.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    // Acknowledge one delivery before reading again so the socket applies backpressure.
    func receiveNext(resetTimeout: Bool) {
        queue.async { [self] in
            guard !finished else { return }
            let now = DispatchTime.now()
            if resetTimeout { sampleDeadline = now + 7 }
            guard now < sampleDeadline else { finish(throwing: TCPError.timedOut); return }
            timeout.schedule(deadline: sampleDeadline)
            next()
        }
    }

    private func next() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, failure in
            guard let self, !finished else { return }
            let bytes = data ?? Data()
            if !bytes.isEmpty || done {
                timeout.schedule(deadline: .distantFuture)
                if case .dropped = continuation.yield(.data(bytes, endOfStream: done)) {
                    finish(throwing: TCPError.bufferFull)
                    return
                }
            }
            if let failure {
                finish(throwing: failure)
            } else if done {
                finish()
            } else if bytes.isEmpty {
                next()
            }
        }
    }

    private func finish(throwing error: Error? = nil) {
        guard !finished else { return }
        finished = true
        timeout.schedule(deadline: .distantFuture)
        continuation.finish(throwing: error)
    }
}

enum TCPError: LocalizedError {
    case invalidAddress, noSamples, timedOut, streamInterrupted, bufferFull

    var errorDescription: String? {
        switch self {
        case .invalidAddress: return tr("请输入主机名、IP 地址，或有效的本地端口。")
        case .noSamples: return tr("TCP 连接没有收到可解析的采样帧。")
        case .timedOut: return tr("TCP 等待连接或数据超时。")
        case .streamInterrupted: return tr("采样已中断。此前收到的数据仍可导出。")
        case .bufferFull: return tr("TCP 采样接收缓冲区已满。已收到的记录仍可打开。")
        }
    }
}
