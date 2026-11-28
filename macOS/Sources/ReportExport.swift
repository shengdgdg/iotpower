import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum ReportExportError: LocalizedError {
    case invalidInput, empty, rendering, clipboard

    var errorDescription: String? {
        switch self {
        case .invalidInput: return tr("请输入有效的图像尺寸或电池参数。")
        case .empty: return tr("所选区间没有采样点。")
        case .rendering: return tr("无法生成图像或报告。")
        case .clipboard: return tr("无法复制波形图片。")
        }
    }
}

struct ReportMeasurements {
    var current = SignalStatistics()
    var voltage = SignalStatistics()
    var power = SignalStatistics()
    private(set) var minimumActiveCurrent: Double?
    private(set) var minimumActivePower: Double?
    let sampleCount: Int
    let duration: Double
    let effectiveDuration: Double
    let energy: Double

    var meanPower: Double? { effectiveDuration > 0 ? energy * (3600 / effectiveDuration) : nil }

    init(_ readings: ArraySlice<Reading>, sampleInterval: Double?, includesGaps: Bool = false) {
        sampleCount = readings.count
        duration = (readings.last?.time ?? 0) - (readings.first?.time ?? 0)
        let maximumStep = includesGaps ? Double.infinity : MeasurementAnalysis.continuityLimit(readings, sampleInterval: sampleInterval)
        var effectiveTime = 0.0
        var consumption = 0.0
        var previous: Reading?
        for reading in readings {
            current.append(reading.current, time: reading.time)
            voltage.append(reading.voltage, time: reading.time)
            power.append(reading.power, time: reading.time)
            if reading.current != 0 {
                minimumActiveCurrent = min(minimumActiveCurrent ?? reading.current, reading.current)
                minimumActivePower = min(minimumActivePower ?? reading.power, reading.power)
            }
            if let previous {
                let step = reading.time - previous.time
                if step > 0, step <= maximumStep {
                    effectiveTime += step
                    // On a continuous recording the Windows report uses the left sample for each interval.
                    consumption += previous.power * (step / 3600)
                }
            }
            previous = reading
        }
        effectiveDuration = includesGaps ? duration : effectiveTime
        energy = consumption
    }
}

struct WindowsReportSeries {
    let readings: [Reading]
    let range: ClosedRange<Double>
    let usesBlockMeans: Bool

    init(_ recording: Recording, range: ClosedRange<Double>) throws {
        guard range.lowerBound.isFinite, range.upperBound.isFinite else { throw ReportExportError.invalidInput }
        let timeline = try recording.windowsBlockTimeline()
        let blocks = timeline.blocks
        let firstCount = blocks[0].rawPointCount
        guard firstCount > 0 else { throw ReportExportError.empty }
        let lowerTime = timeline.relativeTime(range.lowerBound)
        let upperTime = timeline.relativeTime(range.upperBound)
        // FindTimeSampleSmall uses the final block as the upper search sentinel.
        let first = timeline.blockIndex(at: lowerTime, upperBound: blocks.count - 1)
        let last = timeline.blockIndex(at: upperTime, upperBound: blocks.count - 1)
        // ReportPDF switches to block means when the estimated point count reaches its limit.
        let useMeans = blocks.count >= 134_217_728 / firstCount - 1
        var points: [Reading] = []
        for index in first...last {
            try Task.checkCancellation()
            let block = blocks[index]
            let start = timeline.startTime(index)
            if useMeans {
                points.append(Reading(time: start, voltage: block.voltage, current: block.current))
                continue
            }
            guard block.rawPointCount > 0 else { continue }
            let nextTime = index + 1 < blocks.count ? timeline.startTime(index + 1) : start + Recording.blockInterval
            let step = (nextTime - start) / Double(block.rawPointCount)
            for offset in 0..<block.rawPointCount {
                let time = start + step * Double(offset)
                if time < lowerTime { continue }
                if time > upperTime { break }
                let reading = recording.readings[block.firstReadingIndex + offset]
                points.append(Reading(time: time, voltage: reading.voltage, current: reading.current))
            }
        }
        guard let earliest = points.first?.time, let latest = points.last?.time else { throw ReportExportError.empty }
        self.readings = points
        self.range = useMeans ? earliest...latest : lowerTime...upperTime
        self.usesBlockMeans = useMeans
    }
}

@MainActor
enum ReportExport {
    static let chartPNGDimensions = 1...17_000

    static func chartPNG(recording: Recording, range: ClosedRange<Double>, signal: Signal,
                         width: Int, height: Int, style: WaveformStyle = WaveformStyle()) async throws -> Data {
        guard chartPNGDimensions.contains(width), chartPNGDimensions.contains(height) else {
            throw ReportExportError.invalidInput
        }
        let padding: CGFloat = 24
        let layoutSize = CGSize(width: max(width, 480), height: max(height, 280))
        let chartWidth = layoutSize.width - 2 * padding
        let columns = style.columns(for: Int(WaveformView.plotWidth(for: chartWidth)))
        let includesExtrema = style.range != nil
        let readings = recording.readings
        let sampleInterval = recording.detail.interval
        let chart = try await Task.detached(priority: .userInitiated) {
            let waveform = Waveform(readings, signal: signal, duration: nil, position: 1,
                                    range: range, sampleInterval: sampleInterval)
            guard !waveform.visible.isEmpty else { throw ReportExportError.empty }
            let trace = WaveformTrace(waveform, columns: columns, includesExtrema: includesExtrema)
            return PreparedChart(waveform: waveform, trace: trace)
        }.value
        let gradientImage = try waveformGradientImage(for: style)
        let surface = VStack(alignment: .leading, spacing: 12) {
            Text(recording.name).font(.title2.weight(.semibold)).lineLimit(1)
            Text(tr("\(localizedLabel(signal.rawValue))（\(signal.unit)） · \(interval(range)) · \(recording.detail.label)"))
                .font(.callout).foregroundStyle(.secondary)
            WaveformView(waveform: chart.waveform, style: style, preparedTrace: chart.trace,
                         gradientImage: gradientImage, strokeInStrips: true)
                .frame(width: chartWidth)
            Text(tr("IOTPower · 时间（s）")).font(.caption).foregroundStyle(.secondary)
        }
        .padding(padding)
        .frame(width: layoutSize.width, height: layoutSize.height)
        .background(.white)
        .environment(\.colorScheme, .light)
        let drawing = try recordChartLayout(surface, size: layoutSize)
        return try await Task.detached(priority: .userInitiated) {
            guard let provider = CGDataProvider(data: drawing as CFData), let document = CGPDFDocument(provider),
                  let page = document.page(at: 1), let context = bitmapContext(width: width, height: height)
            else { throw ReportExportError.rendering }
            context.scaleBy(x: CGFloat(width) / layoutSize.width, y: CGFloat(height) / layoutSize.height)
            context.drawPDFPage(page)
            guard let image = context.makeImage() else { throw ReportExportError.rendering }
            return try encodeImage(image, as: .png)
        }.value
    }

    private static func waveformGradientImage(for style: WaveformStyle) throws -> CGImage? {
        guard let gradient = style.fillGradient else { return nil }
        // Preserve the varying alpha when recording the chart into a PDF graphics context.
        let strip = Rectangle().fill(LinearGradient(gradient: gradient, startPoint: .top, endPoint: .bottom))
            .frame(width: 1, height: 512).environment(\.colorScheme, .light)
        guard let image = ImageRenderer(content: strip).cgImage else { throw ReportExportError.rendering }
        return image
    }

    private static func recordChartLayout(_ surface: some View, size: CGSize) throws -> Data {
        let data = NSMutableData()
        var bounds = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)
        else { throw ReportExportError.rendering }
        ImageRenderer(content: surface).render { _, draw in
            context.beginPDFPage(nil)
            draw(context)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    static func rasterize(_ surface: some View, width: Int, height: Int) throws -> CGImage {
        let renderer = ImageRenderer(content: surface)
        var image: CGImage?
        renderer.render { size, draw in
            guard size.width > 0, size.height > 0,
                  let context = bitmapContext(width: width, height: height) else { return }
            // Preserve room for labels in the layout and scale to the requested pixels.
            context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
            draw(context)
            image = context.makeImage()
        }
        guard let image else { throw ReportExportError.rendering }
        return image
    }

    private nonisolated static func bitmapContext(width: Int, height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    nonisolated static func encodeImage(_ image: CGImage, as type: UTType) throws -> Data {
        guard let data = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { throw ReportExportError.rendering }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ReportExportError.rendering }
        return data as Data
    }

    static func copyChartPNG(_ data: Data, to pasteboard: NSPasteboard = .general) throws {
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else { throw ReportExportError.clipboard }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { throw ReportExportError.clipboard }
    }

    static func windowPNG(_ window: NSWindow, capturedAt: Date = Date()) throws -> Data {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { throw ReportExportError.rendering }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let snapshot = bitmap.cgImage else { throw ReportExportError.rendering }
        return try markedWindowPNG(snapshot, scale: window.backingScaleFactor, capturedAt: capturedAt)
    }

    static func markedWindowPNG(_ snapshot: CGImage, scale: CGFloat, capturedAt: Date) throws -> Data {
        let width = CGFloat(snapshot.width) / scale
        let height = CGFloat(snapshot.height) / scale
        let caption = HStack {
            Text(tr("IOTPower · 采样工作台")).lineLimit(1)
            Spacer()
            Text(capturedAt.formatted(date: .numeric, time: .standard))
                .lineLimit(1).monospacedDigit()
        }
        .font(.system(size: 12))
        .foregroundStyle(.black)
        .padding(.horizontal, 12)
        .frame(width: width, height: 30)
        .background(.white)
        let content = VStack(spacing: 0) {
            Image(decorative: snapshot, scale: scale).frame(width: width, height: height)
            caption
        }
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = scale
        guard let image = renderer.cgImage,
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw ReportExportError.rendering }
        return data
    }

    static func writePDF(recording: Recording, range: ClosedRange<Double>, product: String, batteryVoltage: Double,
                         batteryCapacity: Double, includeWaveformPage: Bool = false,
                         windowsCalculation: Bool = false,
                         styles: [Signal: WaveformStyle] = [:], to url: URL) async throws {
        guard batteryVoltage.isFinite, batteryVoltage > 0, batteryCapacity.isFinite, batteryCapacity > 0,
              (batteryVoltage * batteryCapacity).isFinite else { throw ReportExportError.invalidInput }

        let paper = CGSize(width: 595, height: 842)
        let pagePadding: CGFloat = 31
        let chartWidth = paper.width - pagePadding * 2
        let plotWidth = Int(WaveformView.plotWidth(for: chartWidth))
        let signals: [Signal] = includeWaveformPage ? [.current, .voltage, .power] : [.current, .voltage]
        let chartStyles = signals.map { styles[$0] ?? WaveformPreferences().style(for: $0) }
        let requests = zip(signals, chartStyles).map { signal, style in
            (signal: signal, columns: style.columns(for: plotWidth), includesExtrema: style.range != nil)
        }
        let sampleInterval = recording.detail.interval
        let (analysis, charts, usesBlockMeans) = try await Task.detached(priority: .userInitiated) {
            let windows = windowsCalculation ? try WindowsReportSeries(recording, range: range) : nil
            let readings = windows?.readings ?? recording.readings
            let plotRange = windows?.range ?? range
            let selected = windows == nil ? readings.readings(inMeasurementRange: range) : readings[...]
            guard !selected.isEmpty else { throw ReportExportError.empty }
            let analysis = ReportMeasurements(selected, sampleInterval: sampleInterval, includesGaps: windowsCalculation)
            let charts = requests.map { request in
                let waveform = Waveform(readings, signal: request.signal, duration: nil, position: 1,
                                        range: plotRange, sampleInterval: sampleInterval, connectsGaps: windowsCalculation)
                let trace = WaveformTrace(waveform, columns: request.columns, includesExtrema: request.includesExtrema)
                return PreparedChart(waveform: waveform, trace: trace)
            }
            return (analysis, charts, windows?.usesBlockMeans == true || recording.detail == .blockValues)
        }.value
        let gradientImages = try chartStyles.map { try waveformGradientImage(for: $0) }
        let generated = Date()
        let buffer = NSMutableData()
        guard let consumer = CGDataConsumer(data: buffer) else { throw ReportExportError.rendering }
        var mediaBox = CGRect(origin: .zero, size: paper)
        guard let pdf = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw ReportExportError.rendering
        }
        func page<Content: View>(_ number: Int, @ViewBuilder content: () -> Content) {
            let surface = VStack(alignment: .leading, spacing: 14) {
                content()
                Spacer(minLength: 0)
                Divider()
                HStack {
                    Text(tr("IOTPower · \(generated.formatted(date: .numeric, time: .standard))"))
                    Spacer()
                    Text("\(number) / \(includeWaveformPage ? 2 : 1)")
                }.font(.caption).foregroundStyle(.secondary)
            }
            .padding(pagePadding)
            .frame(width: paper.width, height: paper.height, alignment: .topLeading)
            .background(.white)
            .environment(\.colorScheme, .light)
            ImageRenderer(content: surface).render { _, draw in
                pdf.beginPDFPage(nil)
                draw(pdf)
                pdf.endPDFPage()
            }
        }
        page(1) {
            heading(tr("功耗测量报告"), product: product, recording: recording, range: range)
            let sampleUnit = usesBlockMeans ? tr("块") : tr("点")
            Text(windowsCalculation
                 ? tr("\(analysis.sampleCount.formatted()) \(sampleUnit)  ·  测试时长 \(formatted(analysis.duration)) s  ·  Windows 2.2.1.2")
                 : tr("\(analysis.sampleCount.formatted()) \(sampleUnit)  ·  测试时长 \(formatted(analysis.duration)) s  ·  有效采样 \(formatted(analysis.effectiveDuration)) s"))
                .font(.callout).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                GridRow {
                    Text(tr("测量量"))
                    Text(tr("最小值"))
                    Text(tr("平均值"))
                    Text(tr("最大值"))
                }.fontWeight(.semibold)
                row(tr("电流（mA）"), minimum: analysis.minimumActiveCurrent, average: analysis.current.average,
                    maximum: analysis.current.maximum)
                row(tr("电压（V）"), minimum: analysis.voltage.minimum, average: analysis.voltage.average,
                    maximum: analysis.voltage.maximum)
                row(tr("功率（mW）"), minimum: analysis.minimumActivePower, average: analysis.meanPower,
                    maximum: analysis.power.maximum)
            }.monospacedDigit()
            Text(windowsCalculation
                 ? tr("电流和功率的最小值只统计非零电流点。平均功率按完整测试时长计算。")
                 : tr("电流和功率的最小值只统计非零电流点。平均功率按有效采样时长计算。"))
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            batteryEstimate(analysis, voltage: batteryVoltage, capacity: batteryCapacity)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                ForEach(charts.indices.prefix(2), id: \.self) { index in
                    reportChart(charts[index], style: chartStyles[index], gradientImage: gradientImages[index],
                                width: chartWidth, height: 94)
                }
            }
        }
        if includeWaveformPage {
            page(2) {
                heading(tr("选区波形"), product: product, recording: recording, range: range)
                ForEach(charts.indices, id: \.self) { index in
                    reportChart(charts[index], style: chartStyles[index], gradientImage: gradientImages[index],
                                width: chartWidth, height: 182)
                }
            }
        }
        pdf.closePDF()
        guard buffer.length > 0 else { throw ReportExportError.rendering }
        let data = buffer as Data
        try await Task.detached(priority: .userInitiated) {
            try data.write(to: url, options: .atomic)
        }.value
    }

    private static func heading(_ title: String, product: String, recording: Recording,
                                range: ClosedRange<Double>) -> some View {
        let instrument = recording.instrument?.label ?? tr("仪表和固件未记录")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 26, weight: .semibold))
            Text(product).font(.title3.weight(.medium)).lineLimit(1)
            Text(recording.name).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            Text([instrument, version.map { tr("软件 \($0)") }, tr("选区 \(interval(range))"), recording.detail.label]
                .compactMap { $0 }.joined(separator: tr("  ·  ")))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private static func batteryEstimate(_ analysis: ReportMeasurements, voltage: Double, capacity: Double) -> some View {
        let observed = analysis.energy
        let average = analysis.meanPower
        let duration = average.flatMap { $0 > 0 ? capacity * voltage / $0 : nil }
        return VStack(alignment: .leading, spacing: 7) {
            Text(tr("耗电与续航估算")).font(.headline)
            Text(tr("电池 \(formatted(voltage)) V · \(formatted(capacity)) mAh")).font(.callout)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                GridRow {
                    Text(tr("项目"))
                    Text(tr("本次测试"))
                    Text(tr("1 小时"))
                    Text(tr("1 天"))
                    Text(tr("30 天"))
                }.fontWeight(.semibold)
                GridRow {
                    Text(tr("能量（mWh）"))
                    Text(formatted(observed))
                    Text(formatted(average))
                    Text(formatted(average.map { $0 * 24 }))
                    Text(formatted(average.map { $0 * 720 }))
                }
                GridRow {
                    Text(tr("电池电量（mAh）"))
                    Text(formatted(observed / voltage))
                    Text(formatted(average.map { $0 / voltage }))
                    Text(formatted(average.map { $0 / voltage * 24 }))
                    Text(formatted(average.map { $0 / voltage * 720 }))
                }
            }.monospacedDigit()
            Text(duration.map { formatted($0) + tr(" 小时预计续航") } ?? tr("正平均功率不足，无法估算续航。"))
                .font(.callout)
        }
    }

    private struct PreparedChart {
        let waveform: Waveform
        let trace: WaveformTrace
    }

    private static func reportChart(_ chart: PreparedChart, style: WaveformStyle, gradientImage: CGImage?,
                                    width: CGFloat, height: CGFloat) -> some View {
        let waveform = chart.waveform
        return VStack(alignment: .leading, spacing: 1) {
            Text(tr("\(localizedLabel(waveform.signal.rawValue))波形（\(waveform.signal.unit)）")).font(.callout.weight(.medium))
            WaveformView(waveform: waveform, style: style, preparedTrace: chart.trace, gradientImage: gradientImage)
                .frame(width: width, height: height)
        }
    }

    private static func row(_ label: String, minimum: Double?, average: Double?, maximum: Double?) -> some View {
        GridRow {
            Text(label)
            Text(formatted(minimum))
            Text(formatted(average))
            Text(formatted(maximum))
        }
    }

    private static func interval(_ range: ClosedRange<Double>) -> String {
        "\(formatted(range.lowerBound)) - \(formatted(range.upperBound)) s"
    }

    private static func formatted(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        if value != 0, !(0.000001..<1_000_000).contains(abs(value)) {
            return value.formatted(.number.notation(.scientific).precision(.significantDigits(1...4)))
        }
        return value.formatted(.number.precision(.fractionLength(0...6)))
    }
}
