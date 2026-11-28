import Foundation
import Network

struct TCPTests {
    @MainActor
    static func run(_ root: URL) async throws {
        let loopback = try TCPEndpoint("23365")
        let host = try TCPEndpoint("meter.local")
        let v4 = try TCPEndpoint("192.0.2.5:9000")
        let v6 = try TCPEndpoint("[::1]:90")
        precondition(loopback.host == "127.0.0.1" && host.port == 23365 && v4.port == 9000 && v6.title == "[::1]:90")
        for invalid in ["", "host:", "host:65536", "[::1]junk", "0", "https://localhost"] {
            do {
                _ = try TCPEndpoint(invalid)
                preconditionFailure("accepted malformed address")
            } catch TCPError.invalidAddress {}
        }

        let first = frame(micros: UInt32.max - 7_999, voltage: 4, current: 2, compressed: false)
        let second = frame(micros: 8_000, voltage: 5, current: 3, compressed: true)
        var decoder = TCPDecoder()
        let samples = decoder.receive(Data([0x00, 0x99]) + first.prefix(19))
        precondition(samples.isEmpty)
        let rest = decoder.receive(first.dropFirst(19) + second + second)
        precondition(rest.count == 160 && rest[0].power == 8 && rest[80].power == 15)
        precondition(abs(rest[80].time - 0.016) < 1e-12 && decoder.skippedFrames == 1)

        let later = frame(micros: 3_992_000, voltage: 6, current: 4, compressed: false)
        let final = frame(micros: 4_000_000, voltage: 7, current: 5, compressed: false)

        let (listener, endpoint) = try await listening { connection in
            connection.start(queue: .global())
            connection.send(content: first.prefix(26), completion: .contentProcessed { _ in
                connection.send(content: first.dropFirst(26) + second, completion: .contentProcessed { _ in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.18) {
                        connection.send(content: later, completion: .contentProcessed { _ in
                            DispatchQueue.global().asyncAfter(deadline: .now() + 0.18) {
                                connection.send(content: final, contentContext: .finalMessage,
                                                isComplete: true, completion: .contentProcessed { _ in })
                            }
                        })
                    }
                })
            })
        }
        defer { listener.cancel() }
        let directory = root.appendingPathComponent("tcp")
        let control = CaptureControl()
        var sought = false
        var readyCount = 0
        let result = await endpoint.capture(options: CaptureOptions(segmentDuration: 1), directory: directory, control: control,
                                            onReady: { readyCount += 1 }) { update in
            precondition(readyCount == 1)
            guard !sought, (update.historyBounds?.upperBound ?? 0) >= 4 else { return }
            precondition((update.readings.first?.time ?? 0) >= 4)
            do {
                let trace = try control.readHistory(0...4.00795, generation: update.generation)
                precondition(trace.readings.count == 240 && trace.readings[0].power == 8)
                precondition(trace.readings[160].time == 4 && trace.readings[160].power == 24)
                sought = true
            } catch {
                preconditionFailure("failed to seek while receiving TCP: \(error)")
            }
        }
        if let issue = result.issue { preconditionFailure(issue) }
        precondition(sought && readyCount == 1 && result.sampleCount == 320)
        precondition(result.recording?.readings.count == 160 && result.droppedFrames == 498)
        precondition(result.recording?.readings.last?.power == 35)
        try await automaticStops(endpoint: endpoint, listener: listener, directory: directory)
        print("PASS: TCP addressing, connection readiness before samples, live seek, LZ4, fragmentation and rollover")

        try await clockAndLateFrames(root)
        try await resynchronizesAfterCorruptFrames()
        try await burstWithSlowConsumer()
        async let beforeSamples: Void = idleAfterMalformedData(receivedSamples: false)
        async let afterSamples: Void = idleAfterMalformedData(receivedSamples: true)
        _ = try await (beforeSamples, afterSamples)
        print("PASS: malformed TCP traffic cannot postpone a missing-sample or interrupted-capture timeout")
    }

    private static func listening(_ accept: @escaping @Sendable (NWConnection) -> Void) async throws -> (NWListener, TCPEndpoint) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
        defer { continuation.finish() }
        listener.stateUpdateHandler = { state in continuation.yield(state) }
        listener.newConnectionHandler = accept
        listener.start(queue: .global())
        for await state in states {
            switch state {
            case .ready:
                guard let port = listener.port else { preconditionFailure("loopback listener") }
                return (listener, try TCPEndpoint("127.0.0.1:\(port.rawValue)"))
            case .failed(let error): throw error
            case .cancelled: throw CancellationError()
            default: break
            }
        }
        throw CancellationError()
    }

    private static func clockAndLateFrames(_ root: URL) async throws {
        let origin = UInt32.max - 7_999
        let frames: [(UInt32, Double, Bool)] = [
            (0, 2, false), (8_000, 3, true), (7_000, 100, false), (15_900, 4, true),
            (15_900, 100, true), (24_000, 5, false), (32_000, .nan, false), (40_000, 6, true)
        ]
        let bytes = frames.reduce(into: Data()) { data, packet in
            data += frame(micros: origin &+ packet.0, voltage: 4, current: packet.1, compressed: packet.2)
        }

        var decoder = TCPDecoder()
        precondition(decoder.receive(frame(micros: origin, voltage: 4, current: 2, compressed: false)).count == 80)
        let ambiguous = frame(micros: origin &+ 0x8000_0000, voltage: 4, current: 100, compressed: false)
        precondition(decoder.receive(ambiguous).isEmpty && decoder.skippedFrames == 0)

        let (listener, endpoint) = try await listening { connection in
            connection.start(queue: .global())
            connection.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in })
        }
        defer { listener.cancel() }
        let directory = root.appendingPathComponent("tcp-clock")
        let expectedStarts = [0.0, 0.008, 0.016, 0.024, 0.04]
        let expectedCurrents = [2.0, 3, 4, 5, 6]
        for _ in 0..<2 {
            let result = await endpoint.capture(options: CaptureOptions(segmentDuration: 30), directory: directory) { _ in }
            precondition(result.issue == nil, result.issue ?? "")
            precondition(result.sampleCount == 400 && result.droppedFrames == 1)
            guard let readings = result.recording?.readings, readings.count == 400 else {
                preconditionFailure("TCP clock recording")
            }
            for (index, reading) in readings.enumerated() {
                let block = index / 80
                let time = expectedStarts[block] + Double(index % 80) * Recording.sampleInterval
                precondition(abs(reading.time - time) < 1e-8)
                precondition(reading.voltage == 4 && reading.current == expectedCurrents[block])
            }
        }
        print("PASS: TCP capture rejects old and invalid frames and preserves rollover, clock alignment and reconnect")
    }

    private static func resynchronizesAfterCorruptFrames() async throws {
        let first = frame(micros: 0, voltage: 4, current: 2, compressed: true)
        let second = frame(micros: 8_000, voltage: 4, current: 3, compressed: false)
        let third = frame(micros: 16_000, voltage: 4, current: 4, compressed: false)
        let fourth = frame(micros: 24_000, voltage: 4, current: 5, compressed: true)
        let invalidMagic = Data([0x99, 0x20, 0x00, 0x02, 0x00])
        let magic = Data([0x04, 0x22, 0x4D, 0x18])
        // Reuse the nested frame's footer so the corrupt outer frame passes its length and footer checks.
        let corruptLength = 4 + magic.count + 3 + third.count
        let corruptFrame = Data([0x99, UInt8(corruptLength >> 8), UInt8(truncatingIfNeeded: corruptLength), 0x02])
            + magic + Data([0, 0, 0]) + third
        let truncatedFrame = Data([0x99, 0x10, 0x00, 0x02]) + magic + Data([0]) + fourth

        var decoder = TCPDecoder()
        precondition(decoder.receive(first.prefix(6)).isEmpty)
        precondition(decoder.receive(first.dropFirst(6)).first?.current == 2)
        precondition(decoder.receive(invalidMagic + second).first?.current == 3)
        precondition(decoder.receive(corruptFrame).first?.current == 4)
        precondition(decoder.receive(truncatedFrame).isEmpty)
        precondition(decoder.receive(Data(), endOfStream: true).first?.current == 5 && decoder.skippedFrames == 0)

        let bytes = first + invalidMagic + second + corruptFrame + truncatedFrame
        let (listener, endpoint) = try await listening { connection in
            connection.start(queue: .global())
            connection.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in })
        }
        defer { listener.cancel() }
        let options = CaptureOptions(segmentDuration: 30, cache: .memory, memoryAutoSave: false)
        let result = await endpoint.capture(options: options) { _ in }
        precondition(result.issue == nil, result.issue ?? "")
        precondition(result.sampleCount == 320 && result.droppedFrames == 0)
        guard let readings = result.recording?.readings, readings.count == 320 else {
            preconditionFailure("TCP recording after corrupt frames")
        }
        for (index, reading) in readings.enumerated() {
            precondition(abs(reading.time - Double(index) * Recording.sampleInterval) < 1e-8)
            precondition(reading.voltage == 4 && reading.current == Double(2 + index / 80))
        }
        print("PASS: TCP recovers subsequent raw and LZ4 frames after corruption, including on EOF")
    }

    private static func burstWithSlowConsumer() async throws {
        let frameCount = 2_000
        let bytes = (0..<frameCount).reduce(into: Data()) { result, index in
            result += frame(micros: UInt32(index * 8_000), voltage: 4, current: index == frameCount - 1 ? 7 : 2,
                            compressed: false)
        }
        let (listener, endpoint) = try await listening { connection in
            connection.start(queue: .global())
            connection.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in })
        }
        defer { listener.cancel() }
        let options = CaptureOptions(segmentDuration: 30, cache: .memory, memoryAutoSave: false)
        let result = await endpoint.capture(options: options, onReady: { Thread.sleep(forTimeInterval: 0.5) }) { _ in }
        precondition(result.issue == nil, result.issue ?? "")
        precondition(result.sampleCount == frameCount * 80 && result.droppedFrames == 0)
        let points = result.recording?.readings
        precondition(points?.count == frameCount * 80 && points?.last?.power == 28)
        precondition(abs((points?.last?.time ?? 0) - 15.9999) < 1e-6)
        print("PASS: TCP backpressure preserves all 160,000 points through a slow consumer and EOF")
    }

    private static func idleAfterMalformedData(receivedSamples: Bool) async throws {
        let first = receivedSamples ? frame(micros: 1_000, voltage: 4, current: 2, compressed: false) : Data([0])
        let partial = Data([0x99, 0x05, 0x09, 0x01, 0x44])
        let (listener, endpoint) = try await listening { connection in
            connection.start(queue: .global())
            connection.send(content: first, completion: .contentProcessed { _ in
                DispatchQueue.global().asyncAfter(deadline: .now() + 4.5) {
                    connection.send(content: partial, completion: .contentProcessed { _ in })
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in connection.cancel() }
            })
        }
        defer { listener.cancel() }
        let start = ContinuousClock.now
        let options = CaptureOptions(segmentDuration: 30, cache: .memory, memoryAutoSave: false)
        let result = await endpoint.capture(options: options) { _ in }
        let elapsed = start.duration(to: .now)
        precondition(elapsed >= .seconds(6) && elapsed < .seconds(10), "unexpected timeout \(elapsed)")
        if receivedSamples {
            precondition(result.issue == TCPError.streamInterrupted.localizedDescription)
            precondition(result.sampleCount == 80 && result.recording?.readings.count == 80)
        } else {
            precondition(result.issue == TCPError.noSamples.localizedDescription)
            precondition(result.sampleCount == 0 && result.recording == nil)
        }
    }

    @MainActor
    private static func automaticStops(endpoint: TCPEndpoint, listener: NWListener, directory: URL) async throws {
        let lowFrame = frame(micros: 0, voltage: 4, current: 0.25, compressed: false)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.send(content: lowFrame, completion: .contentProcessed { error in
                guard error == nil else { connection.cancel(); return }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in connection.cancel() }
            })
        }
        let options = CaptureOptions(segmentDuration: 1, cache: .memory, memoryAutoSave: false)
        let threshold = CaptureControl()
        threshold.apply(CaptureStopRule(current: 1...10))
        let low = await endpoint.capture(options: options, directory: directory, control: threshold) { _ in }
        precondition(low.issue == nil && low.stopReason == .belowLimit(measured: 0.25, limit: 1))
        precondition(low.sampleCount == 80 && low.recording?.readings.count == 80)

        let timer = CaptureControl()
        timer.apply(CaptureStopRule(seconds: 0.05))
        let (updates, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let work = Task {
            defer { continuation.finish() }
            return await endpoint.capture(options: options, directory: directory, control: timer) { _ in
                continuation.yield(())
            }
        }
        var iterator = updates.makeAsyncIterator()
        let first: Void? = await iterator.next()
        precondition(first != nil)
        let triggered = await timer.waitForTimer(seconds: 0.05)
        precondition(triggered)
        work.cancel()
        let timed = await work.value
        precondition(timed.issue == nil && timed.stopReason == .timer && timed.recording?.readings.count == 80)
        print("PASS: TCP lower threshold and elapsed timer close idle sources and retain the capture")
    }

    private static func frame(micros: UInt32, voltage: Double, current: Double, compressed: Bool) -> Data {
        var payload = Data()
        for value in [voltage, current] {
            for _ in 0..<80 {
                withUnsafeBytes(of: value.bitPattern.bigEndian) { payload.append(contentsOf: $0) }
            }
        }
        withUnsafeBytes(of: micros.bigEndian) { payload.append(contentsOf: $0) }
        if compressed {
            var buffer = Data(count: LZ4F_compressFrameBound(payload.count, nil))
            let size = buffer.withUnsafeMutableBytes { output in
                payload.withUnsafeBytes { input in
                    LZ4F_compressFrame(output.baseAddress, output.count, input.baseAddress, input.count, nil)
                }
            }
            precondition(LZ4F_isError(size) == 0)
            payload = buffer.prefix(size)
        }
        let length = payload.count + 5
        return Data([0x99, UInt8(length >> 8), UInt8(truncatingIfNeeded: length), compressed ? 2 : 1])
            + payload + Data([0x33])
    }
}
