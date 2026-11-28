import Foundation

enum FirmwareArchive {
    static let maximumRecordBytes = 2 * 1024 * 1024

    static func srecord(in zip: Data) throws -> Data {
        let invalid = FirmwareInspectionError.unsupportedArchive
        guard zip.count >= 22,
              let end = zip.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards,
                                  in: max(0, zip.count - 65_557)..<zip.count)?.lowerBound,
              end + 22 <= zip.count,
              end + 22 + Int(zip.littleUInt16(at: end + 20)) == zip.count,
              zip.littleUInt32(at: end + 4) == 0,
              zip.littleUInt32(at: end + 8) == 0x0001_0001 else { throw invalid }
        let directory = Int(zip.littleUInt32(at: end + 16))
        let directoryLength = Int(zip.littleUInt32(at: end + 12))
        guard directory + 46 <= end, directory + directoryLength == end,
              zip.littleUInt32(at: directory) == 0x0201_4b50 else { throw invalid }
        let flags = zip.littleUInt16(at: directory + 8)
        let method = zip.littleUInt16(at: directory + 10)
        let crc = zip.littleUInt32(at: directory + 16)
        let packedBytes = Int(zip.littleUInt32(at: directory + 20))
        let unpackedBytes = Int(zip.littleUInt32(at: directory + 24))
        let nameLength = Int(zip.littleUInt16(at: directory + 28))
        let extraLength = Int(zip.littleUInt16(at: directory + 30))
        let commentLength = Int(zip.littleUInt16(at: directory + 32))
        let system = zip[directory + 5]
        let kind = zip.littleUInt32(at: directory + 38) >> 28
        guard (1...maximumRecordBytes).contains(unpackedBytes), packedBytes > 0,
              [UInt16(0), 8, 14].contains(method), flags & 1 == 0,
              (1...255).contains(nameLength), system != 3 || kind == 0 || kind == 8,
              zip.littleUInt16(at: directory + 34) == 0,
              zip.littleUInt32(at: directory + 42) == 0,
              directory + 46 + nameLength + extraLength + commentLength == end else { throw invalid }
        let name = zip[(directory + 46)..<(directory + 46 + nameLength)]
        guard name.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                                 || $0 == 45 || $0 == 46 || $0 == 95 }),
              name.first != 45, name.first != 46 else { throw invalid }

        let dataStart = 30 + nameLength + Int(zip.littleUInt16(at: 28))
        guard zip.littleUInt32(at: 0) == 0x0403_4b50,
              zip.littleUInt16(at: 6) == flags, zip.littleUInt16(at: 8) == method,
              zip.littleUInt16(at: 26) == nameLength,
              dataStart + packedBytes <= directory,
              zip[30..<(30 + nameLength)].elementsEqual(name) else { throw invalid }
        if flags & 8 == 0 {
            guard zip.littleUInt32(at: 14) == crc, zip.littleUInt32(at: 18) == packedBytes,
                  zip.littleUInt32(at: 22) == unpackedBytes else { throw invalid }
        }

        let bytes: Data
        if method == 0 {
            bytes = zip.subdata(in: dataStart..<(dataStart + packedBytes))
        } else {
            if method == 14 {
                guard packedBytes >= 10, zip.littleUInt16(at: dataStart + 2) == 5,
                      zip.littleUInt32(at: dataStart + 5) <= 32 * 1024 * 1024 else { throw invalid }
            }
            bytes = try unpack(zip, member: String(decoding: name, as: UTF8.self), expectedBytes: unpackedBytes)
        }
        guard bytes.count == unpackedBytes, ~firmwareCRC(bytes) == crc else { throw FirmwareInspectionError.checksum }
        return bytes
    }

    private static func unpack(_ zip: Data, member: String, expectedBytes: Int) throws -> Data {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try zip.write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.arguments = ["-xOf", temporary.path, "--", member]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let input = output.fileHandleForReading
        defer { try? input.close() }
        var bytes = Data()
        while let part = try input.read(upToCount: min(32_768, expectedBytes + 1 - bytes.count)), !part.isEmpty {
            bytes.append(part)
            guard bytes.count <= expectedBytes else { throw FirmwareInspectionError.invalidLength }
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw FirmwareInspectionError.unsupportedArchive
        }
        return bytes
    }
}
