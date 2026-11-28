import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum ScriptRequests {
    private static let maxPlotDimension = Int(Int16.max)
    private static let maxPlotPixels = 17_000 * 17_000

    static func handle(_ request: LuaRequest, directory: URL, plotStyle: WaveformStyle = WaveformPreferences().style(for: .current)) async -> String? {
        switch request.operation {
        case "message", "input", "dialog", "dialogCancel":
            return alert(request)
        case "save":
            return savePath(extension: request[0])
        case "plot":
            do {
                try await renderPlot(request, directory: directory, style: plotStyle)
                return ""
            } catch {
                return error.localizedDescription
            }
        case "ccCalibrationPreview":
            do {
                let coefficients = try CCCalibrationPreview.write(request[0], filename: request[1], directory: directory)
                return "ok:" + coefficients.map { String($0) }.joined(separator: ",")
            } catch {
                return error.localizedDescription
            }
        case "ccCalibrationFrame":
            let fields = request[0].split(separator: ",", omittingEmptySubsequences: false)
            guard request.fields.count == 1, fields.count == 8,
                  let frame = CCCalibrationFrame.preview(fields.compactMap({ Double($0) })) else {
                return tr("请输入可编码的四组校准斜率与偏移。")
            }
            let hex = frame.bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
            let fallback = frame.fallbackRanges.map(String.init).joined(separator: ",")
            return "ok:" + hex + "\n" + fallback
        default:
            return nil
        }
    }

    private static func alert(_ request: LuaRequest) -> String? {
        let alert = NSAlert()
        alert.messageText = caption(request[0], fallback: tr("Lua 脚本"))
        alert.informativeText = request[1]
        switch request.operation {
        case "input":
            let field = NSTextField(string: request[2])
            field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: caption(request[3], fallback: tr("好")))
            alert.addButton(withTitle: caption(request[4], fallback: tr("取消")))
            return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
        case "dialog", "dialogCancel":
            alert.addButton(withTitle: caption(request[2], fallback: tr("是")))
            alert.addButton(withTitle: caption(request[3], fallback: tr("否")))
            if request.operation == "dialogCancel" {
                alert.addButton(withTitle: caption(request[4], fallback: tr("取消")))
            }
            switch alert.runModal() {
            case .alertFirstButtonReturn: return "yes"
            case .alertSecondButtonReturn: return "no"
            default: return nil
            }
        default:
            alert.addButton(withTitle: caption(request[2], fallback: tr("好")))
            alert.runModal()
            return nil
        }
    }

    private static func caption(_ text: String, fallback: String) -> String {
        text.isEmpty ? fallback : text
    }

    private static func savePath(extension suffix: String) -> String? {
        let panel = NSSavePanel()
        let type = UTType(filenameExtension: suffix)
        if let type { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = suffix.isEmpty ? "Lua" : "Lua." + suffix
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private static func renderPlot(_ request: LuaRequest, directory: URL, style: WaveformStyle) async throws {
        guard let widthValue = Double(request[5]).flatMap(Int32.init(exactly:)),
              let heightValue = Double(request[6]).flatMap(Int32.init(exactly:)),
              !request[7].isEmpty else { throw ReportExportError.invalidInput }
        // ScottPlot normalizes coordinates below one pixel before creating the bitmap.
        let width = max(1, Int(widthValue))
        let height = max(1, Int(heightValue))
        guard width <= maxPlotDimension, height <= maxPlotDimension, width * height <= maxPlotPixels
        else { throw ReportExportError.invalidInput }
        let minimum = Double(request[8])
        let maximum = Double(request[9])
        guard (request[8].isEmpty || minimum != nil), (request[9].isEmpty || maximum != nil)
        else { throw ReportExportError.invalidInput }
        let destination = URL(fileURLWithPath: request[7], relativeTo: directory).standardizedFileURL
        let type: UTType
        switch destination.pathExtension.lowercased() {
        case "png": type = .png
        case "jpg", "jpeg": type = .jpeg
        case "tif", "tiff": type = .tiff
        case "bmp": type = .bmp
        default: throw ScriptPlotError.unsupportedImageType
        }
        let (x, y, bounds) = try await Task.detached(priority: .userInitiated) {
            let (x, y) = try readPlotData(request)
            guard let bounds = ScriptPlot.verticalBounds(y, minimum: minimum, maximum: maximum) else {
                throw ReportExportError.invalidInput
            }
            let (plotX, plotY) = ScriptPlot.pixelEnvelope(x: x, y: y, width: width)
            return (plotX, plotY, bounds)
        }.value
        let chart = VStack(alignment: .leading, spacing: 10) {
            Text(request[2]).font(.headline).lineLimit(1)
            Text(request[4]).font(.caption).foregroundStyle(.secondary)
            ScriptPlot(x: x, y: y, yBounds: bounds, style: style)
            Text(request[3]).font(.caption).frame(maxWidth: .infinity)
            Text("IOTPower · Lua").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: CGFloat(max(width, 250)), height: CGFloat(max(height, 220)))
        .background(.white)
        .environment(\.colorScheme, .light)
        let image = try ReportExport.rasterize(chart, width: width, height: height)
        try await Task.detached(priority: .userInitiated) {
            let data = try ReportExport.encodeImage(image, as: type)
            try data.write(to: destination, options: .atomic)
        }.value
    }

    private nonisolated static func readPlotData(_ request: LuaRequest) throws -> ([Double], [Double]) {
        guard let file = request.plotData, let count = Int(request[1]), (1...Recording.maxReadings).contains(count),
              request[0].isEmpty || request[0] == "x" else { throw ReportExportError.invalidInput }
        let explicitX = request[0] == "x"
        let axisBytes = count * MemoryLayout<UInt64>.size
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count == axisBytes * (explicitX ? 2 : 1) else { throw ReportExportError.invalidInput }
        return try data.withUnsafeBytes { bytes in
            func decodeAxis(start: Int) throws -> [Double] {
                try (0..<count).map { index in
                    let offset = start + index * MemoryLayout<UInt64>.size
                    let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian
                    let value = Double(bitPattern: bits)
                    guard abs(value) < 1e100 else { throw ReportExportError.invalidInput }
                    return value
                }
            }
            let y = try decodeAxis(start: 0)
            let x = explicitX ? try decodeAxis(start: axisBytes) : y.indices.map(Double.init)
            return (x, y)
        }
    }
}

private enum ScriptPlotError: LocalizedError {
    case unsupportedImageType

    var errorDescription: String? { tr("脚本图表支持 PNG、JPEG、TIFF 和 BMP。") }
}

struct ScriptPlot: View {
    let x: [Double]
    let y: [Double]
    let yBounds: ClosedRange<Double>
    var identityLine = false
    var style = WaveformStyle()

    nonisolated static func verticalBounds(_ samples: [Double], minimum: Double?, maximum: Double?) -> ClosedRange<Double>? {
        guard let dataMinimum = samples.min(), let dataMaximum = samples.max() else { return nil }
        let lower = minimum ?? dataMinimum
        let proposedUpper = maximum ?? (dataMaximum < 0 ? dataMaximum + abs(dataMaximum) * 0.08 : dataMaximum * 1.08)
        guard lower.isFinite, proposedUpper.isFinite, proposedUpper >= lower else { return nil }
        let upper = proposedUpper == lower ? lower + max(1, abs(lower)) * 0.01 : proposedUpper
        guard (upper - lower).isFinite, upper > lower else { return nil }
        return lower...upper
    }

    nonisolated static func pixelEnvelope(x: [Double], y: [Double], width: Int) -> ([Double], [Double]) {
        guard x.count > width * 4, let lower = x.min(), let upper = x.max() else { return (x, y) }
        let span = upper - lower
        func column(_ value: Double) -> Int {
            guard span > 0 else { return 0 }
            return min(width - 1, Int((value - lower) / span * Double(width)))
        }
        var plotX: [Double] = []
        var plotY: [Double] = []
        var first = 0
        var lowest = 0
        var highest = 0
        var currentColumn = column(x[0])
        func appendBucket(through last: Int) {
            // Keep extremes in sampling order, including the endpoints that connect adjacent columns.
            var previous = first - 1
            for index in [first, min(lowest, highest), max(lowest, highest), last] where index > previous {
                plotX.append(x[index])
                plotY.append(y[index])
                previous = index
            }
        }
        for index in x.indices.dropFirst() {
            let nextColumn = column(x[index])
            if nextColumn != currentColumn {
                appendBucket(through: index - 1)
                currentColumn = nextColumn
                first = index
                lowest = index
                highest = index
            } else {
                if y[index] < y[lowest] { lowest = index }
                if y[index] > y[highest] { highest = index }
            }
        }
        appendBucket(through: x.count - 1)
        return (plotX, plotY)
    }

    var body: some View {
        Canvas { canvas, size in
            let rect = CGRect(x: 54, y: 10, width: max(1, size.width - 65), height: max(1, size.height - 33))
            let minimumX = x.min() ?? 0
            let maximumX = x.max() ?? 1
            let horizontalPadding = minimumX == maximumX ? max(1, abs(minimumX)) * 0.01 : 0
            let left = minimumX - horizontalPadding
            let right = maximumX + horizontalPadding
            var grid = Path()
            for tick in 0...4 {
                let ratio = Double(tick) / 4
                let y = rect.maxY - ratio * rect.height
                grid.move(to: CGPoint(x: rect.minX, y: y))
                grid.addLine(to: CGPoint(x: rect.maxX, y: y))
                canvas.draw(label(yBounds.lowerBound + ratio * (yBounds.upperBound - yBounds.lowerBound)),
                            at: CGPoint(x: rect.minX - 6, y: y), anchor: .trailing)
            }
            let horizontalTicks = min(4, max(1, Int(rect.width / 90)))
            for tick in 0...horizontalTicks {
                let ratio = Double(tick) / Double(horizontalTicks)
                let x = rect.minX + ratio * rect.width
                grid.move(to: CGPoint(x: x, y: rect.minY))
                grid.addLine(to: CGPoint(x: x, y: rect.maxY))
                canvas.draw(label(left + ratio * (right - left)), at: CGPoint(x: x, y: rect.maxY + 11),
                            anchor: tick == 0 ? .leading : (tick == horizontalTicks ? .trailing : .center))
            }
            canvas.stroke(grid, with: .color(.black.opacity(0.13)))
            var plot = canvas
            plot.clip(to: Path(rect))
            func position(x: Double, y: Double) -> CGPoint {
                let vertical = (y - yBounds.lowerBound) / (yBounds.upperBound - yBounds.lowerBound)
                let clipped = min(1000, max(-1000, vertical))
                return CGPoint(x: rect.minX + (x - left) / (right - left) * rect.width,
                               y: rect.maxY - clipped * rect.height)
            }
            if identityLine {
                var reference = Path()
                reference.move(to: position(x: left, y: left))
                reference.addLine(to: position(x: right, y: right))
                plot.stroke(reference, with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
            var line = Path()
            for index in x.indices {
                let point = position(x: x[index], y: y[index])
                if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
                if index == 0 && x.count == 1 {
                    plot.fill(Path(ellipseIn: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)),
                              with: .color(style.line))
                }
            }
            if let fillColor = style.fill, x.count > 1, let first = x.first, let last = x.last {
                var fill = line
                fill.addLine(to: position(x: last, y: yBounds.lowerBound))
                fill.addLine(to: position(x: first, y: yBounds.lowerBound))
                fill.closeSubpath()
                plot.fill(fill, with: .linearGradient(Gradient(colors: [fillColor.opacity(0.36), fillColor.opacity(0.03)]),
                                                      startPoint: CGPoint(x: rect.minX, y: rect.minY),
                                                      endPoint: CGPoint(x: rect.minX, y: rect.maxY)))
            }
            plot.stroke(line, with: .color(style.line), lineWidth: 1.25)
        }
    }

    private func label(_ value: Double) -> Text {
        let magnitude = abs(value)
        let format = FloatingPointFormatStyle<Double>.number.grouping(.never)
        let text = magnitude >= 100_000 || (magnitude > 0 && magnitude < 0.001)
            ? value.formatted(format.notation(.scientific).precision(.significantDigits(1...3)))
            : value.formatted(format.precision(.significantDigits(1...5)))
        return Text(text)
            .font(.system(size: 10, design: .monospaced))
            .foregroundColor(.secondary)
    }
}
