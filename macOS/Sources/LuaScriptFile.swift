import Foundation

struct LuaScriptFile {
    let text: String
    let bytes: Data

    // Match Windows File.ReadAllText for Unicode scripts. UTF-32LE shares the UTF-16LE prefix.
    private static let marks: [(bytes: [UInt8], encoding: String.Encoding, unitWidth: Int)] = [
        ([0xff, 0xfe, 0x00, 0x00], .utf32LittleEndian, 4),
        ([0x00, 0x00, 0xfe, 0xff], .utf32BigEndian, 4),
        ([0xef, 0xbb, 0xbf], .utf8, 1),
        ([0xff, 0xfe], .utf16LittleEndian, 2),
        ([0xfe, 0xff], .utf16BigEndian, 2),
    ]

    init(contentsOf url: URL) throws {
        let bytes = try Data(contentsOf: url)
        let mark = Self.marks.first { bytes.starts(with: $0.bytes) }
        let body = bytes.dropFirst(mark?.bytes.count ?? 0)
        guard body.count.isMultiple(of: mark?.unitWidth ?? 1),
              let text = String(data: body, encoding: mark?.encoding ?? .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding, userInfo: [NSFilePathErrorKey: url.path])
        }
        self.text = text
        self.bytes = bytes
    }

    init(text: String) {
        self.text = text
        bytes = Data(text.utf8)
    }
}
