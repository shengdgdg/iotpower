import SwiftUI

enum Signal: String, CaseIterable, Identifiable {
    case current = "电流"
    case voltage = "电压"
    case power = "功率"

    var id: Self { self }

    var unit: String {
        switch self {
        case .current: return "mA"
        case .voltage: return "V"
        case .power: return "mW"
        }
    }

    func value(_ reading: Reading) -> Double {
        switch self {
        case .current: return reading.current
        case .voltage: return reading.voltage
        case .power: return reading.power
        }
    }
}

struct Waveform {
    let bounds: ClosedRange<Double>
    let visible: ArraySlice<Reading>
    let signal: Signal
    let low: Double
    let high: Double
    let average: Double
    let sampleInterval: Double?
    private let connectsGaps: Bool
    let peakTime: Double?

    init(_ readings: [Reading], signal: Signal, duration: Double?, position: Double,
         range: ClosedRange<Double>? = nil, sampleInterval: Double? = nil, connectsGaps: Bool = false) {
        self.signal = signal
        self.sampleInterval = sampleInterval
        self.connectsGaps = connectsGaps
        let firstTime = readings.first?.time ?? 0
        let recorded = firstTime...(readings.last?.time ?? firstTime)
        bounds = range ?? WaveformNavigation.displayedBounds(in: recorded, duration: duration, position: position)
        visible = readings.readings(inMeasurementRange: bounds)
        var minValue = Double.infinity
        var maxValue = -Double.infinity
        var sum = 0.0
        var peak: Double?
        for reading in visible {
            let value = signal.value(reading)
            minValue = min(minValue, value)
            if value > maxValue {
                maxValue = value
                peak = reading.time
            }
            sum += value
        }
        low = visible.isEmpty ? 0 : minValue
        high = visible.isEmpty ? 1 : maxValue
        average = visible.isEmpty ? 0 : sum / Double(visible.count)
        peakTime = peak
    }

    func forEachTracePoint(columns: Int, positiveOnly: Bool,
                           onExtrema: ((ClosedRange<Double>, ClosedRange<Double>) -> Void)? = nil,
                           _ add: (Reading, Bool) -> Void) {
        let values = visible
        let stride = max(1, (values.count + max(columns, 1) - 1) / max(columns, 1))
        let maximumStep = connectsGaps ? Double.infinity : MeasurementAnalysis.continuityLimit(values, sampleInterval: sampleInterval)
        var index = values.startIndex
        var connected = false
        while index < values.endIndex {
            let first = index
            if positiveOnly, signal.value(values[first]) <= 0 {
                connected = false
                index += 1
                continue
            }
            if first > values.startIndex, values[first].time - values[first - 1].time > maximumStep {
                connected = false
            }
            var low = first
            var high = first
            index += 1
            while index < min(first + stride, values.endIndex) {
                let value = signal.value(values[index])
                if (positiveOnly && value <= 0) || values[index].time - values[index - 1].time > maximumStep { break }
                if value < signal.value(values[low]) { low = index }
                if value > signal.value(values[high]) { high = index }
                index += 1
            }
            if let onExtrema, low != high, values[first].time < values[index - 1].time {
                onExtrema(values[first].time...values[index - 1].time, signal.value(values[low])...signal.value(values[high]))
            }
            var previousIndex: Int?
            for point in [first, min(low, high), max(low, high), index - 1] where point != previousIndex {
                add(values[point], !connected)
                connected = true
                previousIndex = point
            }
        }
    }
}

struct WaveformTrace {
    struct Point {
        let time: Double
        let value: Double
        let startsSegment: Bool
    }

    struct Extrema {
        let time: ClosedRange<Double>
        let values: ClosedRange<Double>
    }

    let columns: Int
    let points: [Point]
    let extrema: [Extrema]

    init(_ waveform: Waveform, columns: Int, includesExtrema: Bool) {
        self.columns = columns
        var points: [Point] = []
        var extrema: [Extrema] = []
        let addExtrema: ((ClosedRange<Double>, ClosedRange<Double>) -> Void)? = includesExtrema ? { time, values in
            extrema.append(Extrema(time: time, values: values))
        } : nil
        waveform.forEachTracePoint(columns: columns, positiveOnly: false, onExtrema: addExtrema) { reading, startsSegment in
            points.append(Point(time: reading.time, value: waveform.signal.value(reading), startsSegment: startsSegment))
        }
        self.points = points
        self.extrema = extrema
    }
}

enum SelectionEndpoint: String, CaseIterable, Identifiable {
    case start = "起点"
    case end = "终点"

    var id: Self { self }

    func move(_ range: ClosedRange<Double>, by seconds: Double, within bounds: ClosedRange<Double>) -> ClosedRange<Double> {
        let start = min(bounds.upperBound, max(bounds.lowerBound, range.lowerBound))
        let end = min(bounds.upperBound, max(start, range.upperBound))
        let minimumWidth = min(0.0001, end - start)
        switch self {
        case .start:
            return max(bounds.lowerBound, min(end - minimumWidth, start + seconds))...end
        case .end:
            return start...min(bounds.upperBound, max(start + minimumWidth, end + seconds))
        }
    }
}

enum WaveformNavigation {
    static func displayedBounds(in recorded: ClosedRange<Double>, duration: Double?, position: Double) -> ClosedRange<Double> {
        let first = recorded.lowerBound
        let entireDuration = max(Recording.sampleInterval, recorded.upperBound - first)
        let width = min(duration ?? entireDuration, entireDuration)
        let start = first + (entireDuration - width) * position
        let end = position >= 1 ? max(first + entireDuration, recorded.upperBound) : start + width
        return start...end
    }

    static func exportRange(in recorded: ClosedRange<Double>, selection: ClosedRange<Double>?,
                            zoom: ClosedRange<Double>?, duration: Double?, position: Double) -> ClosedRange<Double> {
        let range = selection ?? zoom ?? displayedBounds(in: recorded, duration: duration, position: position)
        return range.clamped(to: recorded)
    }

    static func viewport(_ current: ClosedRange<Double>, within bounds: ClosedRange<Double>,
                         scale: Double = 1, shift: Double = 0, center: Double? = nil) -> ClosedRange<Double> {
        let duration = bounds.upperBound - bounds.lowerBound
        let span = current.upperBound - current.lowerBound
        let width = min(duration, max(0.001, span * scale))
        let midpoint = center ?? (current.lowerBound + span / 2 + span * shift)
        let start = max(bounds.lowerBound, min(midpoint - width / 2, bounds.upperBound - width))
        return start...min(bounds.upperBound, start + width)
    }

    static func zoom(_ current: ClosedRange<Double>, within bounds: ClosedRange<Double>, around anchor: Double,
                     scale: Double) -> ClosedRange<Double> {
        let width = current.upperBound - current.lowerBound
        guard width > 0 else { return current }
        let newWidth = min(bounds.upperBound - bounds.lowerBound, max(0.001, width * scale))
        let fraction = min(1, max(0, (anchor - current.lowerBound) / width))
        return viewport(current, within: bounds, scale: scale, center: anchor + newWidth * (0.5 - fraction))
    }

    static func adjustFixedAxis(_ bounds: ClosedRange<Double>, steps: Double, scaling: Bool) -> ClosedRange<Double>? {
        let width = bounds.upperBound - bounds.lowerBound
        if scaling {
            let nextWidth = width * pow(0.95, steps)
            guard nextWidth >= min(width, 0.001) else { return nil }
            return WaveformPreferences.bounds(lower: bounds.lowerBound, upper: bounds.lowerBound + nextWidth)
        }
        let shift = -0.01 * steps * width
        return WaveformPreferences.bounds(lower: bounds.lowerBound + shift, upper: bounds.upperBound + shift)
    }

    static func nearestSampleIndex(to time: Double, in readings: ArraySlice<Reading>) -> Int? {
        guard let first = readings.first, let last = readings.last else { return nil }
        if time <= first.time { return readings.startIndex }
        if time >= last.time { return readings.endIndex - 1 }
        var lower = readings.startIndex
        var upper = readings.endIndex - 1
        while upper - lower > 1 {
            let middle = lower + (upper - lower) / 2
            if readings[middle].time < time { lower = middle }
            else { upper = middle }
        }
        return time - readings[lower].time <= readings[upper].time - time ? lower : upper
    }
}

enum WaveformAxis: String, CaseIterable, Identifiable {
    case adaptive = "自适应"
    case maximum = "按记录最大值"
    case logarithmic = "对数"
    case fixed = "固定范围"

    var id: Self { self }

    func bounds(for waveform: Waveform, fixed: ClosedRange<Double>, maximum: Double?) -> ClosedRange<Double> {
        if self == .fixed { return fixed }
        if self == .logarithmic {
            let positives = waveform.visible.lazy.map(waveform.signal.value).filter { $0 > 0 }
            guard let low = positives.min(), let high = positives.max() else { return -6...0 }
            let bottom = log10(low)
            return bottom...max(bottom + 0.05, log10(high))
        }
        let low = self == .maximum ? min(0, waveform.low) : waveform.low
        let high = self == .maximum ? max(waveform.high, maximum ?? 0) : waveform.high
        let padding = max(high - low, max(max(abs(low), abs(high)) * 1e-12, 0.001)) * 0.08
        return max(-Double.greatestFiniteMagnitude, low - padding)...min(Double.greatestFiniteMagnitude, high + padding)
    }
}

struct WaveformView: View {
    private static let strokeStripWidth: CGFloat = 512

    let waveform: Waveform
    var axis: WaveformAxis = .adaptive
    var fixedBounds: ClosedRange<Double> = 0...100
    var globalMaximum: Double? = nil
    var reference: Double? = nil
    var cursor: Double? = nil
    var selection: Binding<ClosedRange<Double>?>? = nil
    var style = WaveformStyle()
    var pointerAction: ((WaveformPointerAction, Double) -> Bool)? = nil
    var preparedTrace: WaveformTrace? = nil
    var gradientImage: CGImage? = nil
    var strokeInStrips = false

    @State private var draft: ClosedRange<Double>?

    var body: some View {
        Canvas { canvas, size in
            draw(canvas, in: plotArea(size))
        }
        .overlay {
            if let selection {
                GeometryReader { geometry in
                    Rectangle()
                        .fill(.clear)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 5)
                                .onChanged { gesture in
                                    draft = range(gesture, area: plotArea(geometry.size))
                                }
                                .onEnded { gesture in
                                    if let range = range(gesture, area: plotArea(geometry.size)) {
                                        selection.wrappedValue = range
                                    }
                                    draft = nil
                                }
                        )
                }
                .accessibilityHidden(true)
            }
        }
        .background {
            if let pointerAction {
                GeometryReader { geometry in
                    WaveformPointerInput { action, location in
                        let area = plotArea(geometry.size)
                        guard area.contains(location) else { return false }
                        return pointerAction(action, timeAt(x: location.x, area: area))
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .accessibilityHidden(true)
                }
            }
        }
        .accessibilityLabel(tr("\(localizedLabel(waveform.signal.rawValue))波形，\(waveform.visible.count) 个采样点"))
        .accessibilityValue(waveform.visible.isEmpty ? tr("无数据") :
            tr("最低 \(waveform.low) \(waveform.signal.unit)，最高 \(waveform.high) \(waveform.signal.unit)"))
    }

    static func plotWidth(for viewWidth: CGFloat) -> CGFloat {
        max(1, viewWidth - 96)
    }

    private func plotArea(_ size: CGSize) -> CGRect {
        CGRect(x: 74, y: 16, width: Self.plotWidth(for: size.width), height: max(1, size.height - 52))
    }

    private func range(_ gesture: DragGesture.Value, area: CGRect) -> ClosedRange<Double>? {
        guard area.contains(gesture.startLocation) else { return nil }
        let a = timeAt(x: gesture.startLocation.x, area: area)
        let b = timeAt(x: gesture.location.x, area: area)
        guard a != b else { return nil }
        return min(a, b)...max(a, b)
    }

    private func timeAt(x: CGFloat, area: CGRect) -> Double {
        let fraction = max(0, min(1, (x - area.minX) / area.width))
        return waveform.bounds.lowerBound + fraction * (waveform.bounds.upperBound - waveform.bounds.lowerBound)
    }

    private func draw(_ canvas: GraphicsContext, in area: CGRect) {
        let yBounds = axis.bounds(for: waveform, fixed: fixedBounds, maximum: globalMaximum)
        let bounds = waveform.bounds

        func xAt(_ time: Double) -> Double {
            area.minX + (time - bounds.lowerBound) / max(bounds.upperBound - bounds.lowerBound, 1e-12) * area.width
        }
        func yAt(_ value: Double) -> Double {
            let mapped = axis == .logarithmic ? log10(value) : value
            let lower = yBounds.lowerBound
            let upper = yBounds.upperBound
            let ratio = (upper - lower).isFinite
                ? (mapped - lower) / (upper - lower)
                : (mapped / 2 - lower / 2) / (upper / 2 - lower / 2)
            return area.maxY - ratio * area.height
        }

        let labelSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let yLabelHeight = canvas.resolve(axisText("0")).measure(in: labelSize).height
        let yIntervals = max(1, Int(min(5, area.height / (yLabelHeight + 2))))
        var grid = Path()
        for tick in 0...yIntervals {
            let ratio = Double(tick) / Double(yIntervals)
            let y = area.maxY - area.height * ratio
            grid.move(to: CGPoint(x: area.minX, y: y))
            grid.addLine(to: CGPoint(x: area.maxX, y: y))
            let axisValue = yBounds.lowerBound * (1 - ratio) + yBounds.upperBound * ratio
            let value = axis == .logarithmic ? pow(10, axisValue) : axisValue
            let label = value.formatted(.number.precision(.fractionLength(0...6)))
            canvas.draw(axisText(label), at: CGPoint(x: area.minX - 9, y: y), anchor: .trailing)
        }
        let timeFormat = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...4))
        let lastLabel = canvas.resolve(axisText(bounds.upperBound.formatted(timeFormat) + " s"))
        let lastLabelStart = area.maxX - lastLabel.measure(in: labelSize).width
        let labelSpacing: CGFloat = 4
        var nextLabelStart = area.minX
        for tick in 0...5 {
            let ratio = Double(tick) / 5
            let x = area.minX + ratio * area.width
            grid.move(to: CGPoint(x: x, y: area.minY))
            grid.addLine(to: CGPoint(x: x, y: area.maxY))
            let location = CGPoint(x: x, y: area.maxY + 15)
            if tick == 5 {
                canvas.draw(lastLabel, at: location, anchor: .trailing)
                continue
            }
            let time = bounds.lowerBound + ratio * (bounds.upperBound - bounds.lowerBound)
            let label = canvas.resolve(axisText(time.formatted(timeFormat) + " s"))
            let width = label.measure(in: labelSize).width
            let start = tick == 0 ? x : x - width / 2
            let next = start + width + labelSpacing
            if tick == 0 || (start >= nextLabelStart && next <= lastLabelStart) {
                canvas.draw(label, at: location, anchor: tick == 0 ? .leading : .center)
                nextLabelStart = next
            }
        }
        canvas.stroke(grid, with: .color(.primary.opacity(0.11)), lineWidth: 1)
        var plot = canvas
        plot.clip(to: Path(area))
        let columns = style.columns(for: Int(area.width))
        let prepared = preparedTrace.flatMap { trace in
            trace.columns == columns && axis != .logarithmic ? trace : nil
        }
        let stripTrace = strokeInStrips && area.width > Self.strokeStripWidth ? prepared : nil
        var trace = Path()
        var isolated = Path()
        var fillPath = Path()
        var extremaPath = Path()
        var firstPoint: CGPoint?
        var lastPoint: CGPoint?
        var segmentSize = 0

        func closeFill() {
            guard style.fill != nil, segmentSize > 1, let firstPoint, let lastPoint else { return }
            fillPath.addLine(to: CGPoint(x: lastPoint.x, y: area.maxY))
            fillPath.addLine(to: CGPoint(x: firstPoint.x, y: area.maxY))
            fillPath.closeSubpath()
        }
        let addExtrema: ((ClosedRange<Double>, ClosedRange<Double>) -> Void)? = style.range.map { _ in
            { time, values in
                let left = xAt(time.lowerBound)
                let top = yAt(values.upperBound)
                extremaPath.addRect(CGRect(x: left, y: top, width: xAt(time.upperBound) - left,
                                           height: yAt(values.lowerBound) - top))
            }
        }
        func addPoint(time: Double, value: Double, startsSegment: Bool) {
            let point = CGPoint(x: xAt(time), y: yAt(value))
            if startsSegment {
                if segmentSize == 1, let lastPoint {
                    isolated.addEllipse(in: CGRect(x: lastPoint.x - 1.5, y: lastPoint.y - 1.5, width: 3, height: 3))
                }
                closeFill()
                segmentSize = 0
                firstPoint = point
                if stripTrace == nil { trace.move(to: point) }
                if style.fill != nil { fillPath.move(to: point) }
            } else {
                if stripTrace == nil { trace.addLine(to: point) }
                if style.fill != nil { fillPath.addLine(to: point) }
            }
            segmentSize += 1
            lastPoint = point
        }
        if let prepared {
            for extrema in prepared.extrema { addExtrema?(extrema.time, extrema.values) }
            for point in prepared.points {
                addPoint(time: point.time, value: point.value, startsSegment: point.startsSegment)
            }
        } else {
            waveform.forEachTracePoint(columns: columns, positiveOnly: axis == .logarithmic,
                                       onExtrema: addExtrema) { value, startsSegment in
                addPoint(time: value.time, value: waveform.signal.value(value), startsSegment: startsSegment)
            }
        }
        closeFill()
        if let gradientImage {
            var filled = plot
            filled.clip(to: fillPath)
            filled.draw(Image(decorative: gradientImage, scale: 1), in: area)
        } else if let gradient = style.fillGradient {
            plot.fill(fillPath, with: .linearGradient(gradient,
                startPoint: CGPoint(x: area.minX, y: area.minY), endPoint: CGPoint(x: area.minX, y: area.maxY)))
        }
        if let range = style.range { plot.fill(extremaPath, with: .color(range)) }
        if let selected = draft ?? selection?.wrappedValue {
            let rect = CGRect(x: xAt(selected.lowerBound), y: area.minY,
                              width: xAt(selected.upperBound) - xAt(selected.lowerBound), height: area.height)
            plot.fill(Path(rect), with: .color(style.selection.opacity(0.16)))
        }
        if let reference, waveform.signal == .current, (axis != .logarithmic || reference > 0) {
            var line = Path()
            line.move(to: CGPoint(x: area.minX, y: yAt(reference)))
            line.addLine(to: CGPoint(x: area.maxX, y: yAt(reference)))
            plot.stroke(line, with: .color(.orange), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
        if let cursor {
            var line = Path()
            line.move(to: CGPoint(x: xAt(cursor), y: area.minY))
            line.addLine(to: CGPoint(x: xAt(cursor), y: area.maxY))
            plot.stroke(line, with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
        let stroke = StrokeStyle(lineWidth: 1.4, lineJoin: .round)
        if let stripTrace {
            strokeStrips(stripTrace.points, in: area, on: plot, stroke: stroke, xAt: xAt, yAt: yAt)
        } else {
            plot.stroke(trace, with: .color(style.line), style: stroke)
        }
        plot.fill(isolated, with: .color(style.line))
        if let point = lastPoint {
            plot.fill(Path(ellipseIn: CGRect(x: point.x - 2.5, y: point.y - 2.5, width: 5, height: 5)),
                      with: .color(style.line))
        }
    }

    private func strokeStrips(_ points: [WaveformTrace.Point], in area: CGRect, on plot: GraphicsContext,
                              stroke: StrokeStyle, xAt: (Double) -> Double, yAt: (Double) -> Double) {
        let overlap = ceil(stroke.lineWidth)
        var first = 0
        var end = 0
        for left in stride(from: area.minX, to: area.maxX, by: Self.strokeStripWidth) {
            let right = min(left + Self.strokeStripWidth, area.maxX)
            while first < points.count && xAt(points[first].time) < left - overlap { first += 1 }
            end = max(end, first)
            while end < points.count && xAt(points[end].time) <= right + overlap { end += 1 }
            // Include a vertex on each side to keep long lines and round joins continuous at the clip edge.
            let start = max(0, first - 1)
            let stop = min(points.count, end + 1)
            guard stop - start > 1 else { continue }
            var path = Path()
            for index in start..<stop {
                let point = points[index]
                let position = CGPoint(x: xAt(point.time), y: yAt(point.value))
                if index == start || point.startsSegment {
                    path.move(to: position)
                } else {
                    path.addLine(to: position)
                }
            }
            var strip = plot
            strip.clip(to: Path(CGRect(x: left, y: area.minY, width: right - left, height: area.height)))
            strip.stroke(path, with: .color(style.line), style: stroke)
        }
    }

    private func axisText(_ label: String) -> Text {
        Text(label).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
    }
}
