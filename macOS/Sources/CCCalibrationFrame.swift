import Foundation

struct CCCalibrationFrame {
    let bytes: Data
    let fallbackRanges: [Int]

    // The Windows CC branch scales in Double, then serializes each coefficient as Float32.
    // Keep its factors and arithmetic order separate from the firmware's fallback constants.
    private static let scales = [0.1, 10.0, 10.0, 10.0]
    private static let divisors = [4_095_000.0, 20_673_355.95, 206_713.09285714285, 2046.6642857142858]

    // CC 1.3.2 promotes each received Float32 slope to Double for these comparisons.
    private static let acceptedSlopes = [
        0.0000555001...0.0000678334,
        0.001197431...0.001221378,
        0.110045026...0.134230746,
        11.10454357...13.57221991,
    ]

    static func preview(_ coefficients: [Double]) -> CCCalibrationFrame? {
        guard coefficients.count == 8, coefficients.allSatisfy(\.isFinite) else { return nil }
        var frame = Data([0x55, 0xaa, 0x40, 0x09])
        var fallbackRanges: [Int] = []
        for index in scales.indices {
            let slope = Float(coefficients[index * 2] * 2500 * scales[index] / divisors[index])
            let offset = Float(coefficients[index * 2 + 1])
            guard slope.isFinite, offset.isFinite else { return nil }
            frame.appendLE(slope.bitPattern)
            frame.appendLE(offset.bitPattern)
            if !acceptedSlopes[index].contains(Double(slope)) {
                fallbackRanges.append(index + 1)
            }
        }
        frame.append(Data(repeating: 0, count: 26))
        frame.append(contentsOf: [0x0a, 0x0d])
        return CCCalibrationFrame(bytes: frame, fallbackRanges: fallbackRanges)
    }
}
