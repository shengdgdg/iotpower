import CoreGraphics
import Foundation

enum StartupImageFormat: String, CaseIterable, Identifiable {
    case cc = "CC"
    case pro = "Pro"

    var id: Self { self }
    var model: OutputModel { self == .cc ? .cc : .pro }
    var width: Int { self == .cc ? 180 : 280 }
    var height: Int { self == .cc ? 180 : 240 }
    var description: String { self == .cc ? tr("180 × 180 · LVGL 8 位索引色") : tr("280 × 240 · LVGL RGB565") }
    var byteCount: Int { self == .cc ? 33_428 : 134_404 }
    var header: UInt32 { self == .cc ? 0x1682_d00a : 0x1e04_6004 }
    var slot: Int { (self == .cc ? 225_280 : 524_288) - 12_288 }
}

struct StartupImage {
    let format: StartupImageFormat
    private let pixels: Data

    init(_ data: Data, format: StartupImageFormat) throws {
        let source = Data(data)
        guard source.count == format.byteCount, source.littleUInt32(at: 0) == format.header else {
            throw FirmwareInspectionError.invalidStartupImage
        }
        self.format = format
        pixels = Data(source.dropFirst(4))
    }

    func preview() throws -> CGImage {
        let area = format.width * format.height
        var rgba = Data(capacity: area * 4)
        if format == .cc {
            for index in pixels.dropFirst(1024) {
                let offset = Int(index) * 4
                let alpha = Int(pixels[offset + 3])
                rgba.append(UInt8((Int(pixels[offset + 2]) * alpha + 127) / 255))
                rgba.append(UInt8((Int(pixels[offset + 1]) * alpha + 127) / 255))
                rgba.append(UInt8((Int(pixels[offset]) * alpha + 127) / 255))
                rgba.append(UInt8(alpha))
            }
        } else {
            for offset in stride(from: 0, to: pixels.count, by: 2) {
                let packed = pixels.littleUInt16(at: offset)
                let red = UInt8((packed >> 11) & 31)
                let green = UInt8((packed >> 5) & 63)
                let blue = UInt8(packed & 31)
                rgba.append(red << 3 | red >> 2)
                rgba.append(green << 2 | green >> 4)
                rgba.append(blue << 3 | blue >> 2)
                rgba.append(0xff)
            }
        }
        guard let provider = CGDataProvider(data: rgba as CFData),
              let result = CGImage(width: format.width, height: format.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: format.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw FirmwareInspectionError.invalidStartupImage }
        return result
    }

    static func package(firmware: Data, format: StartupImageFormat, image: StartupImage?,
                        background: (UInt8, UInt8, UInt8)) throws -> Data {
        guard firmware.count <= format.slot, FirmwareInspection.matchesStartupBase(firmware, target: format.model) else {
            throw FirmwareInspectionError.unverifiedStartupBase
        }
        guard image?.format == nil || image?.format == format else { throw FirmwareInspectionError.invalidStartupImage }
        var package = firmware
        package.append(Data(repeating: 0xff, count: format.slot - package.count))
        if let image {
            package.append(contentsOf: [1, background.0, background.1, background.2])
            package.append(image.pixels)
        } else {
            package.append(contentsOf: [0, 0, 0, 0])
        }
        return package
    }
}
