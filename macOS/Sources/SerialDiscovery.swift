import Foundation
import IOKit

extension SerialPort {
    static func verifiedAvailable() throws -> [Self] {
        guard let matching = IOServiceMatching("IOSerialBSDClient") else { throw SerialDiscoveryError.registry(KERN_FAILURE) }
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard result == KERN_SUCCESS else { throw SerialDiscoveryError.registry(result) }
        defer { IOObjectRelease(iterator) }

        var ports: [Self] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            guard let path = property("IOCalloutDevice", of: service) as? String, path.hasPrefix("/dev/cu."),
                  IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  isOriginalUSBAdapter(service) else { continue }
            ports.append(Self(path: path, registryID: id))
        }
        return ports.sorted { $0.path < $1.path }
    }

    private static func property(_ key: String, of entry: io_registry_entry_t) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func isOriginalUSBAdapter(_ service: io_registry_entry_t) -> Bool {
        var entry = service
        defer { if entry != service { IOObjectRelease(entry) } }
        for _ in 0..<24 {
            if let vendor = property("idVendor", of: entry) as? NSNumber,
               let product = property("idProduct", of: entry) as? NSNumber {
                return vendor.intValue == 0x10c4 && product.intValue == 0xea60
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, "IOService", &parent) == KERN_SUCCESS else { return false }
            if entry != service { IOObjectRelease(entry) }
            entry = parent
        }
        return false
    }
}

enum SerialDiscoveryError: LocalizedError {
    case registry(Int32), replaced

    var errorDescription: String? {
        switch self {
        case .registry(let code): return tr("无法读取系统串口清单（\(code)）。")
        case .replaced: return tr("所选 V1 串口已变化，请刷新列表。")
        }
    }
}
