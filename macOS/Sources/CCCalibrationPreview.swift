import AppKit
import SwiftUI

@MainActor
enum CCCalibrationPreview {
    private struct Fit {
        let title: String
        let readings: [Double]
        let reference: [Double]
        let slope: Double
        let offset: Double
        let offsetUnit: String
        let bounds: ClosedRange<Double>

        init(title: String, readings: [Double], reference: [Double], offsetUnit: String, offsetScale: Double) throws {
            let delta = readings[1] - readings[0]
            guard delta != 0 else { throw CalibrationPreviewError.repeatedReading(title) }
            let slope = (reference[1] - reference[0]) / delta
            let offset = (reference[0] - slope * readings[0]) * offsetScale
            guard slope.isFinite, offset.isFinite else { throw CalibrationPreviewError.invalidPoints }
            self.title = title
            self.readings = readings
            self.reference = reference
            self.slope = slope
            self.offset = offset
            self.offsetUnit = offsetUnit
            let lower = min(readings[0], readings[1], reference[0], reference[1])
            let upper = max(readings[0], readings[1], reference[0], reference[1])
            bounds = lower...upper
        }
    }

    static func write(_ fields: String, filename: String, directory: URL) throws -> [Double] {
        let points = fields.split(separator: ",", omittingEmptySubsequences: false)
        let values = points.compactMap { field -> Double? in
            guard let value = Double(field), value.isFinite, abs(value) < 1e100 else { return nil }
            return value
        }
        guard !filename.isEmpty, points.count == 16,
              values.count == 16 else { throw CalibrationPreviewError.invalidPoints }

        let ranges: [(title: String, offsetUnit: String, offsetScale: Double)] = [
            (tr("电压（V）"), "V", 1),
            (tr("500 µA 档（µA）"), "µA", 1),
            (tr("50 mA 档（mA）"), "µA", 1000),
            (tr("5 A 档（A）"), "µA", 1_000_000)
        ]
        let fits = try ranges.enumerated().map { index, range in
            let start = index * 4
            return try Fit(title: range.title, readings: [values[start], values[start + 2]],
                           reference: [values[start + 1], values[start + 3]],
                           offsetUnit: range.offsetUnit, offsetScale: range.offsetScale)
        }
        let content = VStack(alignment: .leading, spacing: 16) {
            Text(tr("CC 校准预览")).font(.title2.weight(.semibold))
            Text(tr("横轴为 CC 读数，纵轴为参考值。虚线表示两者相等。"))
                .font(.callout).foregroundStyle(.secondary)
            Grid(horizontalSpacing: 22, verticalSpacing: 20) {
                GridRow {
                    graph(fits[0])
                    graph(fits[1])
                }
                GridRow {
                    graph(fits[2])
                    graph(fits[3])
                }
            }
        }
        .padding(24)
        .frame(width: 840, height: 650)
        .background(.white)
        .environment(\.colorScheme, .light)

        let renderer = ImageRenderer(content: content)
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw ReportExportError.rendering }
        let output = URL(fileURLWithPath: filename, relativeTo: directory).standardizedFileURL
        try png.write(to: output, options: .atomic)
        return fits.flatMap { [$0.slope, $0.offset] }
    }

    private static func graph(_ fit: Fit) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(fit.title).font(.headline)
            Text(tr("斜率 \(number(fit.slope)) · 偏移 \(number(fit.offset)) \(fit.offsetUnit)"))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            ScriptPlot(x: fit.readings, y: fit.reference, yBounds: fit.bounds, identityLine: true)
        }
    }

    private static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.significantDigits(1...6)))
    }
}

private enum CalibrationPreviewError: LocalizedError {
    case invalidPoints, repeatedReading(String)

    var errorDescription: String? {
        switch self {
        case .invalidPoints: return tr("请输入四档各两组有限的读数和参考值。")
        case .repeatedReading(let range): return tr("\(range) 的两次读数相同，无法求斜率。")
        }
    }
}
