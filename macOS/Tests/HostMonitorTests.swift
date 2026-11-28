import Foundation

struct HostMonitorTests {
    @MainActor
    static func run(_ root: URL, app: URL) async throws {
        counters()
        let resources = try LuaResources.bundled(Bundle(url: app)!)
        let source = resources.scripts.appendingPathComponent("CC 资源上报.lua")
        let script = try String(contentsOf: source, encoding: .utf8)
        let file = root.appendingPathComponent("CC 资源上报.lua")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let zone = TimeZone(secondsFromGMT: 28_800)!
        let sample = HostMonitorSnapshot(cpu: 10, memory: 20, gpu: 0, date: date, timeZone: zone)
        let missingGPU = HostMonitorSnapshot(cpu: 10, memory: 20, gpu: nil, date: date, timeZone: zone)

        var log = ""
        let runner = LuaRunner(readHostMonitor: { sample })
        let result = await runner.run(script: """
            local data = assert(apiGetHostMonitorData())
            assert(data.cpu == 10 and data.memory == 20 and data.gpu == 0)
            assert(data.year == 2023 and data.month == 11 and data.day == 15 and data.hour == 6 and data.minute == 13)
            assert(not apiSendMonitorData(data.cpu, data.memory, data.gpu, data.year, data.month, data.day, data.hour, data.minute))
            """, file: file, resources: resources, modules: root) { log += $0 } onRequest: { _ in
                preconditionFailure("unexpected external script request")
            }
        precondition(result == .finished, "\(result) \(log)")

        let control = CaptureControl()
        var writes: [[UInt8]] = []
        let transport = Task { @MainActor in
            while control.isActive, !Task.isCancelled {
                control.sendCCCommand(firmwareVersion: "1.3.2") { writes.append($0) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { transport.cancel() }
        let instrument = LuaInstrumentSession(model: .cc, capture: control)
        let complete = await LuaRunner(readHostMonitor: { sample }).run(script: script, file: file, resources: resources,
                                                                        modules: root, instrument: instrument) {
            log += $0
        } onRequest: { _ in preconditionFailure("unexpected external script request") }
        let expected = [UInt8]([0x55, 0xaa, 0x40, 0xf0, 10, 20, 0, 0xe7, 0x07, 11, 15, 6, 13])
            + [UInt8](repeating: 0, count: 49) + [0x0a, 0x0d]
        precondition(complete == .finished && writes == [expected] && log.contains("GPU 0%") && log.contains("已通过 USB 发送"), "\(complete) \(log)")

        log = ""
        let incomplete = await LuaRunner(readHostMonitor: { missingGPU }).run(script: script, file: file, resources: resources,
                                                                              modules: root, instrument: instrument) {
            log += $0
        } onRequest: { _ in preconditionFailure("unexpected external script request") }
        precondition(incomplete == .finished && writes == [expected] && log.contains("GPU 未读到") && log.contains("跳过本次上报"), "\(incomplete) \(log)")
        print("PASS: Mac host metrics, timezone, unavailable GPU, and one exact CC resource frame from the bundled Lua script")
    }

    private static func counters() {
        let first = HostMonitorSnapshot.CPUTicks(user: 10, system: 30, idle: 100, nice: 1)
        let second = HostMonitorSnapshot.CPUTicks(user: 15, system: 40, idle: 120, nice: 6)
        precondition(first.busyPercent(until: second) == 50 && first.busyPercent(until: first) == nil)
        let beforeWrap = HostMonitorSnapshot.CPUTicks(user: UInt32.max - 1, system: 30, idle: 100, nice: 1)
        let afterWrap = HostMonitorSnapshot.CPUTicks(user: 3, system: 30, idle: 115, nice: 1)
        precondition(beforeWrap.busyPercent(until: afterWrap) == 25)
        precondition(HostMonitorSnapshot.memoryPercent(anonymous: 8, wired: 4, compressed: 4, pageSize: 4096, physicalMemory: 131_072) == 50)
        precondition(HostMonitorSnapshot.memoryPercent(anonymous: 32, wired: 4, compressed: 4, pageSize: 4096, physicalMemory: 131_072) == 100)
        precondition(HostMonitorSnapshot.memoryPercent(anonymous: 8, wired: 4, compressed: 4, pageSize: 0, physicalMemory: 131_072) == nil)
        let key = "Device Utilization %"
        precondition(HostMonitorSnapshot.utilization([key: 0]) == 0)
        precondition(HostMonitorSnapshot.utilization([key: 49.8]) == 50)
        for rejected in [[key: true], [key: "5"], [key: 101], [key: Double.nan], [:]] as [[String: Any]] {
            precondition(HostMonitorSnapshot.utilization(rejected) == nil)
        }
    }
}
