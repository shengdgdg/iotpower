import CoreFoundation
import Darwin
import Foundation
import IOKit

struct HostMonitorSnapshot {
    let cpu: UInt8?
    let memory: UInt8?
    let gpu: UInt8?
    let date: Date
    var timeZone = TimeZone.current

    var scriptFields: String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        guard let year = parts.year, (1...65_535).contains(year), let month = parts.month, let day = parts.day,
              let hour = parts.hour, let minute = parts.minute else { return nil }
        let readings = [cpu, memory, gpu].map { $0.map(String.init) ?? "" }
        return (readings + [year, month, day, hour, minute].map(String.init)).joined(separator: ",")
    }

    static func read() async throws -> HostMonitorSnapshot {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var cpu: UInt8?
        if let first = CPUTicks.read(from: host) {
            try await Task.sleep(for: .milliseconds(250))
            if let second = CPUTicks.read(from: host) {
                cpu = first.busyPercent(until: second)
                if cpu == nil {
                    try await Task.sleep(for: .milliseconds(250))
                    cpu = CPUTicks.read(from: host).flatMap { second.busyPercent(until: $0) }
                }
            }
        }
        try Task.checkCancellation()
        return HostMonitorSnapshot(cpu: cpu, memory: memoryPercent(from: host), gpu: gpuPercent(), date: Date())
    }

    struct CPUTicks {
        let user: UInt32
        let system: UInt32
        let idle: UInt32
        let nice: UInt32

        func busyPercent(until next: CPUTicks) -> UInt8? {
            let busy = UInt64(next.user &- user) + UInt64(next.system &- system) + UInt64(next.nice &- nice)
            let total = busy + UInt64(next.idle &- idle)
            guard total > 0 else { return nil }
            return UInt8((Double(busy) * 100 / Double(total)).rounded())
        }

        fileprivate static func read(from host: host_t) -> CPUTicks? {
            var info = host_cpu_load_info_data_t()
            let capacity = MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size
            var count = mach_msg_type_number_t(capacity)
            let result = withUnsafeMutablePointer(to: &info) { info in
                info.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                    host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
                }
            }
            guard result == KERN_SUCCESS, Int(count) == capacity else { return nil }
            let ticks = info.cpu_ticks
            return CPUTicks(user: ticks.0, system: ticks.1, idle: ticks.2, nice: ticks.3)
        }
    }

    static func memoryPercent(anonymous: UInt32, wired: UInt32, compressed: UInt32,
                              pageSize: UInt64, physicalMemory: UInt64) -> UInt8? {
        guard pageSize > 0, physicalMemory > 0 else { return nil }
        let pages = UInt64(anonymous) + UInt64(wired) + UInt64(compressed)
        let ratio = min(1, Double(pages) * Double(pageSize) / Double(physicalMemory))
        return UInt8((ratio * 100).rounded())
    }

    private static func memoryPercent(from host: host_t) -> UInt8? {
        var info = vm_statistics64_data_t()
        let wordSize = MemoryLayout<integer_t>.size
        let capacity = MemoryLayout<vm_statistics64_data_t>.size / wordSize
        guard let anonymousOffset = MemoryLayout<vm_statistics64_data_t>.offset(of: \.internal_page_count) else { return nil }
        let minimumCount = (anonymousOffset + MemoryLayout<natural_t>.size + wordSize - 1) / wordSize
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &info) { info in
            info.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, Int(count) >= minimumCount else { return nil }
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        return memoryPercent(anonymous: info.internal_page_count, wired: info.wire_count, compressed: info.compressor_page_count,
                             pageSize: UInt64(pageSize), physicalMemory: ProcessInfo.processInfo.physicalMemory)
    }

    static func utilization(_ statistics: [String: Any]) -> UInt8? {
        guard let value = statistics["Device Utilization %"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let percent = value.doubleValue
        guard (0...100).contains(percent) else { return nil }
        return UInt8(percent.rounded())
    }

    private static func gpuPercent() -> UInt8? {
        var iterator: io_iterator_t = 0
        guard let match = IOServiceMatching("IOAccelerator"),
              IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var highest: UInt8?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let property = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)
            if let statistics = property?.takeRetainedValue() as? [String: Any], let percent = utilization(statistics) {
                highest = max(highest ?? 0, percent)
            }
        }
        return highest
    }
}
