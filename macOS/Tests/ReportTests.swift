import AppKit
import ImageIO
import PDFKit

struct ReportTests {
    @MainActor
    static func run(_ root: URL) async throws {
        let source = Recording.example()
        let range = 0.02...0.9
        let plot = root.appendingPathComponent("plot.png")
        let report = root.appendingPathComponent("report.pdf")
        let png = try await ReportExport.chartPNG(recording: source, range: range, signal: .voltage, width: 800, height: 450)
        try png.write(to: plot, options: .atomic)
        let bitmap = NSBitmapImageRep(data: try Data(contentsOf: plot))
        precondition(bitmap?.pixelsWide == 800 && bitmap?.pixelsHigh == 450)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        try ReportExport.copyChartPNG(png, to: pasteboard)
        precondition(pasteboard.data(forType: .png) == png)
        let pastedImage = NSImage(pasteboard: pasteboard)
        precondition(pastedImage?.size == NSSize(width: 800, height: 450))
        do {
            let invalidPNG = try await ReportExport.chartPNG(recording: source, range: range, signal: .voltage,
                                                            width: 17_001, height: 450)
            try ReportExport.copyChartPNG(invalidPNG, to: pasteboard)
            preconditionFailure("invalid chart size")
        } catch ReportExportError.invalidInput {
            precondition(pasteboard.data(forType: .png) == png)
        }
        guard let snapshot = bitmap?.cgImage else { preconditionFailure("missing PNG image") }
        let marked = try ReportExport.markedWindowPNG(snapshot, scale: 2, capturedAt: Date(timeIntervalSince1970: 0))
        let screenshot = NSBitmapImageRep(data: marked)
        precondition(screenshot?.pixelsWide == 800 && screenshot?.pixelsHigh == 510)
        try await waveformFill(root)
        try await ReportExport.writePDF(recording: source, range: range, product: "示例设备", batteryVoltage: 3.7,
                                        batteryCapacity: 500, to: report)
        let pdf = CGPDFDocument(report as CFURL)
        precondition(pdf?.numberOfPages == 1 && pdf?.page(at: 1)?.getBoxRect(.mediaBox).width == 595)
        let input = [
            Reading(time: 0, voltage: 2, current: 0),
            Reading(time: 1, voltage: 2, current: 5),
            Reading(time: 2, voltage: 3, current: 6),
            Reading(time: 10, voltage: 2, current: 3),
            Reading(time: 11, voltage: 2, current: 3)
        ]
        let metrics = ReportMeasurements(input[...], sampleInterval: nil)
        precondition(metrics.minimumActiveCurrent == 3 && metrics.minimumActivePower == 6)
        precondition(metrics.duration == 11 && metrics.effectiveDuration == 3 && metrics.sampleCount == 5)
        precondition(abs(metrics.energy * 3600 - 16) < 1e-12 && abs((metrics.meanPower ?? 0) - 16.0 / 3) < 1e-12)
        let noLoad = ReportMeasurements(input.prefix(1), sampleInterval: 1)
        precondition(noLoad.minimumActiveCurrent == nil && noLoad.minimumActivePower == nil && noLoad.meanPower == nil)
        let detailed = root.appendingPathComponent("report-detail.pdf")
        let fixture = Recording(name: "对照记录", readings: input, detail: .unverified,
                                instrument: Recording.Instrument(model: .cc, firmwareVersion: "1.3.2"))
        try await ReportExport.writePDF(recording: fixture, range: 0...11, product: "示例设备", batteryVoltage: 4,
                                        batteryCapacity: 500, includeWaveformPage: true, to: detailed)
        let document = PDFDocument(url: detailed)
        precondition(document?.pageCount == 2)
        let summary = document?.page(at: 0)?.string ?? ""
        let plots = document?.page(at: 1)?.string ?? ""
        precondition(summary.contains("1.3.2") && summary.contains("本次测试") && summary.contains("续航"))
        precondition(summary.contains("3,840") || summary.contains("3840"))
        precondition(plots.contains("电流波形") && plots.contains("电压波形") && plots.contains("功率波形"))
        try await exportViewport(root)
        try await longAxisLabels(root)
        try await chartPNGSizeLimits()
        try await chartStrokeJoins()
        print("PASS: PNG dimensions, waveform clipboard, gap-safe fill, screenshot caption, report metrics and waveform pages")
        try await windowsCalculation(root)
    }

    @MainActor
    private static func windowsCalculation(_ root: URL) async throws {
        let path = root.appendingPathComponent("report-blocks.csv")
        let data = "time,Voltage(V),Current(mA),raw voltage data(V),raw current data(mA)\n"
            + "2024-11-28T00:00:00.0000000,4,40,3;3;3;3,1;2;3;4\n"
            + "2024-11-28T00:00:00.0080000,4,50,4;4;4;4,5;6;7;8\n"
            + "2024-11-28T00:00:00.0240000,4,60,5;5;5;5,9;10;11;12\n"
        try data.write(to: path, atomically: true, encoding: .utf8)
        let recording = try Recording.load(path)
        let range = 0.002...0.016
        let series = try WindowsReportSeries(recording, range: range)
        precondition(series.readings.map(\.current) == [2, 3, 4, 5, 6, 7])
        precondition(series.readings.map(\.time) == [0.002, 0.004, 0.006, 0.008, 0.012, 0.016])
        let metrics = ReportMeasurements(series.readings[...], sampleInterval: Recording.sampleInterval, includesGaps: true)
        precondition(metrics.duration == 0.014 && metrics.sampleCount == 6)
        precondition(abs(metrics.energy * 3600 - 0.23) < 1e-12)
        precondition(abs((metrics.meanPower ?? 0) - 0.23 / 0.014) < 1e-12)
        let waveform = Waveform(series.readings, signal: .current, duration: nil, position: 1, range: series.range,
                                sampleInterval: Recording.sampleInterval, connectsGaps: true)
        let trace = WaveformTrace(waveform, columns: 20, includesExtrema: false)
        precondition(trace.points.filter(\.startsSegment).count == 1)
        let output = root.appendingPathComponent("report-windows.pdf")
        try await ReportExport.writePDF(recording: recording, range: range, product: "Windows report fixture", batteryVoltage: 4,
                                        batteryCapacity: 500, includeWaveformPage: true, windowsCalculation: true, to: output)
        let document = PDFDocument(url: output)
        let text = document?.page(at: 0)?.string ?? ""
        precondition(document?.pageCount == 2 && text.contains("Windows 2.2.1.2") && text.contains("16.428571"))
        precondition(text.contains("0.014 s") && text.contains("0.000064"))
        do {
            try await ReportExport.writePDF(recording: recording, range: 0.024...0.0243, product: "Windows empty", batteryVoltage: 4,
                                            batteryCapacity: 500, windowsCalculation: true, to: output)
            preconditionFailure("Windows original excludes the final block of a multi-block report")
        } catch ReportExportError.empty {
            precondition(PDFDocument(url: output)?.pageCount == 2)
        }
        print("PASS: Windows PDF uses reconstructed block time, full-span energy, matching chart data and labelled output")
    }

    @MainActor
    private static func chartStrokeJoins() async throws {
        let points = (0...1_656).compactMap { index -> Reading? in
            if (1_016...1_032).contains(index) { return nil }
            return Reading(time: Double(index) * Recording.sampleInterval, voltage: 4, current: index == 512 ? 120 : 2)
        }
        let chart = Recording(name: "Strip joins", readings: points, detail: .raw)
        let data = try await ReportExport.chartPNG(recording: chart, range: 0...points.last!.time, signal: .current,
                                                   width: 1800, height: 450,
                                                   style: WaveformStyle(line: .red.opacity(0.55), fill: .blue))
        guard let image = NSBitmapImageRep(data: data) else { preconditionFailure("missing tiled export") }
        func lineCoverage(at x: Int) -> Int {
            (0..<image.pixelsHigh).filter { y in
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return color.redComponent > color.greenComponent + 0.2 && color.redComponent > color.blueComponent + 0.2
            }.count
        }
        // PNG columns are measured from the left chart margin at 98 px.
        precondition((608...612).map(lineCoverage(at:)).max()! > 100)
        precondition((1119...1125).allSatisfy { lineCoverage(at: $0) == 0 })
        precondition(lineCoverage(at: 1110) > 0 && lineCoverage(at: 1134) > 0)
        let flatJoin = (1632...1636).map(lineCoverage(at:))
        precondition(flatJoin.first! > 0 && flatJoin.allSatisfy { $0 == flatJoin.first })
        print("PASS: wide PNG keeps strokes continuous over strip joins and preserves a boundary peak and gap")
    }

    @MainActor
    private static func chartPNGSizeLimits() async throws {
        let capture = Recording.example()
        for (width, height) in [(1, 1), (17_000, 540), (600, 17_000)] {
            let data = try await ReportExport.chartPNG(recording: capture, range: 0...1, signal: .current,
                                                       width: width, height: height)
            let image = CGImageSourceCreateWithData(data as CFData, nil)
            let properties = image.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            precondition(properties?[kCGImagePropertyPixelWidth] as? Int == width)
            precondition(properties?[kCGImagePropertyPixelHeight] as? Int == height)
        }
        do {
            _ = try await ReportExport.chartPNG(recording: capture, range: 0...1, signal: .current, width: 480, height: 0)
            preconditionFailure("accepted zero image height")
        } catch ReportExportError.invalidInput {}
        print("PASS: PNG pixel dimensions from 1 to 17000 per axis, including wide and tall exports")
    }

    @MainActor
    private static func longAxisLabels(_ root: URL) async throws {
        let source = Recording(name: "Long axis", readings: [
            Reading(time: 0, voltage: 4, current: 1),
            Reading(time: 900.0079, voltage: 4, current: 8),
        ])
        let pdf = root.appendingPathComponent("long-axis.pdf")
        try await ReportExport.writePDF(recording: source, range: 0...900.0079, product: "Long axis device", batteryVoltage: 4,
                                        batteryCapacity: 500, includeWaveformPage: true, to: pdf)
        let text = PDFDocument(url: pdf)?.page(at: 1)?.string ?? ""
        precondition(text.contains("180.0016 s") && text.contains("900.0079 s"))
        precondition(!text.contains("720.0063"))
        print("PASS: long PDF axis retains endpoints and omits overlapping labels")
    }

    @MainActor
    private static func exportViewport(_ root: URL) async throws {
        let readings = (0...50).map { index in
            Reading(time: Double(index) / 10, voltage: 4, current: index == 40 ? 900 : Double(index))
        }
        let source = Recording(name: "Viewport sample", readings: readings, detail: .unverified)
        let visible = WaveformNavigation.exportRange(in: 0...5, selection: nil, zoom: nil,
                                                       duration: 1, position: 0.25)
        let dashboard = Waveform(readings, signal: .current, duration: 1, position: 0.25)
        precondition(visible == 1...2 && visible == dashboard.bounds)
        precondition(WaveformNavigation.exportRange(in: 0...5, selection: 0.5...0.7, zoom: 3...4,
                                                     duration: 1, position: 0.25) == 0.5...0.7)
        precondition(WaveformNavigation.exportRange(in: 0...5, selection: nil, zoom: 3...4,
                                                     duration: 1, position: 0.25) == 3...4)
        precondition(WaveformNavigation.exportRange(in: 0...5, selection: nil, zoom: nil,
                                                     duration: nil, position: 1) == 0...5)
        precondition(WaveformNavigation.exportRange(in: 5...5, selection: nil, zoom: nil,
                                                     duration: nil, position: 1) == 5...5)

        let pdf = root.appendingPathComponent("report-viewport.pdf")
        try await ReportExport.writePDF(recording: source, range: visible, product: "Viewport device",
                                        batteryVoltage: 4, batteryCapacity: 500, includeWaveformPage: true, to: pdf)
        let document = PDFDocument(url: pdf)
        let summary = document?.page(at: 0)?.string ?? ""
        let plot = document?.page(at: 1)?.string ?? ""
        precondition(summary.contains("1 - 2 s") && summary.contains("11 点") && !summary.contains("900"))
        precondition(plot.contains("1 - 2 s"))

        let image = try await ReportExport.chartPNG(recording: source, range: visible, signal: .current, width: 800, height: 450)
        let selected = Recording(name: source.name, readings: Array(readings[10...20]), detail: .unverified)
        let expected = try await ReportExport.chartPNG(recording: selected, range: visible, signal: .current,
                                                       width: 800, height: 450)
        precondition(image == expected)
        print("PASS: PDF and PNG export the visible preset with selection and zoom taking precedence")
    }

    @MainActor
    private static func waveformFill(_ root: URL) async throws {
        let times = [0.0, 0.4, 0.8, 2.2, 2.6, 3.0]
        let levels = [1.0, 3.0, 2.0, 2.0, 4.0, 3.0]
        let readings = zip(times, levels).map { Reading(time: $0, voltage: 4, current: $1) }
        let source = Recording(name: "Fill", readings: readings, detail: .unverified)
        let waveform = Waveform(readings, signal: .current, duration: nil, position: 1, range: 0...3)
        var spread: [ClosedRange<Double>] = []
        waveform.forEachTracePoint(columns: 1, positiveOnly: false, onExtrema: { time, values in
            spread.append(time)
            precondition(values == (time.lowerBound == 0 ? 1...3 : 2...4))
        }) { _, _ in }
        precondition(spread == [0...0.8, 2.2...3])
        let prepared = WaveformTrace(waveform, columns: 1, includesExtrema: true)
        precondition(prepared.points.filter(\.startsSegment).map(\.time) == [0, 2.2])
        precondition(prepared.points.map(\.value).max() == 4)
        precondition(prepared.extrema.map(\.time) == spread)
        precondition(prepared.extrema.map(\.values) == [1...3, 2...4])
        func image(_ name: String, style: WaveformStyle) async throws -> NSBitmapImageRep {
            let file = root.appendingPathComponent(name)
            let png = try await ReportExport.chartPNG(recording: source, range: 0...3, signal: .current,
                                                      width: 800, height: 450, style: style)
            try png.write(to: file, options: .atomic)
            guard let bitmap = NSBitmapImageRep(data: try Data(contentsOf: file)) else { preconditionFailure("missing chart") }
            return bitmap
        }
        let plain = try await image("unfilled.png", style: WaveformStyle(line: .blue))
        let filled = try await image("filled.png", style: WaveformStyle(line: .blue, fill: .purple, range: .blue.opacity(0.35)))
        precondition((0..<450).contains { plain.colorAt(x: 175, y: $0) != filled.colorAt(x: 175, y: $0) })
        precondition((0..<450).allSatisfy { plain.colorAt(x: 425, y: $0) == filled.colorAt(x: 425, y: $0) })
        let gradient = try await image("gradient.png", style: WaveformStyle(line: .blue, fill: .purple))
        let saturation = (0..<450).compactMap { y -> CGFloat? in
            guard let original = plain.colorAt(x: 175, y: y)?.usingColorSpace(.sRGB),
                  min(original.redComponent, original.greenComponent, original.blueComponent) > 0.98,
                  let colored = gradient.colorAt(x: 175, y: y)?.usingColorSpace(.sRGB) else { return nil }
            let spread = max(colored.redComponent, colored.greenComponent, colored.blueComponent)
                - min(colored.redComponent, colored.greenComponent, colored.blueComponent)
            return spread > 0.025 ? spread : nil
        }
        guard let low = saturation.min(), let high = saturation.max() else { preconditionFailure("missing fill gradient") }
        precondition(high < 0.5 && high - low > 0.03)

        let pdf = root.appendingPathComponent("gradient.pdf")
        try await ReportExport.writePDF(recording: source, range: 0...3, product: "Gradient",
                                        batteryVoltage: 4, batteryCapacity: 500, includeWaveformPage: true,
                                        styles: [.current: WaveformStyle(line: .black, fill: .purple),
                                                 .voltage: WaveformStyle(line: .black),
                                                 .power: WaveformStyle(line: .black)], to: pdf)
        guard let document = CGPDFDocument(pdf as CFURL) else { preconditionFailure("missing gradient PDF") }
        for pageNumber in 1...2 {
            guard let page = document.page(at: pageNumber),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: 595, height: 842, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { preconditionFailure("could not render report page \(pageNumber)") }
            context.drawPDFPage(page)
            guard let image = context.makeImage() else { preconditionFailure("missing rendered report") }
            let bitmap = NSBitmapImageRep(cgImage: image)
            func purpleSaturation(at x: Int) -> [CGFloat] {
                (0..<bitmap.pixelsHigh).compactMap { y in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          color.redComponent - color.greenComponent > 0.02,
                          color.blueComponent - color.greenComponent > 0.025 else { return nil }
                    return color.blueComponent - color.greenComponent
                }
            }
            let samples = purpleSaturation(at: 163)
            guard let low = samples.min(), let high = samples.max() else {
                preconditionFailure("missing PDF fill on page \(pageNumber)")
            }
            precondition(high < 0.5 && high - low > 0.04)
            precondition(purpleSaturation(at: 323).isEmpty)
        }
        print("PASS: translucent PDF fill and unfilled capture gap on both report pages")
    }
}
