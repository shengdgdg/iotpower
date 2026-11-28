import AppKit
import SwiftUI

@MainActor
final class SelectionStatisticsPanel {
    private let window: NSPanel
    private let host: NSHostingController<SelectionStatisticsView>
    private var task: Task<Void, Never>?
    private var usesWindowsCalculation = false

    init() {
        host = NSHostingController(rootView: SelectionStatisticsView(range: 0...0, detail: .unverified,
                                                                    usesWindowsCalculation: nil, analysis: nil))
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 530, height: 310),
                         styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        window.title = tr("IOTPower 选区统计")
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.contentViewController = host
        window.center()
    }

    var isVisible: Bool { window.isVisible }

    func show(_ recording: Recording, range: ClosedRange<Double>) {
        update(recording, range: range)
        window.makeKeyAndOrderFront(nil)
    }

    func update(_ recording: Recording, range: ClosedRange<Double>) {
        task?.cancel()
        let detail = recording.detail
        var calculationChoice: Binding<Bool>?
        if recording.supportsWindowsSelection {
            calculationChoice = Binding(get: { [weak self] in self?.usesWindowsCalculation ?? false },
                                        set: { [weak self] useWindows in
                guard let self, usesWindowsCalculation != useWindows else { return }
                usesWindowsCalculation = useWindows
                update(recording, range: range)
            })
        } else {
            usesWindowsCalculation = false
        }
        let useWindows = usesWindowsCalculation
        host.rootView = SelectionStatisticsView(range: range, detail: detail, usesWindowsCalculation: calculationChoice,
                                                analysis: nil)
        task = Task {
            let calculation = Task.detached(priority: .userInitiated) { () -> SelectionStatisticsResult in
                if useWindows { return .windows(WindowsSelectionAnalysis(recording, range: range)) }
                let samples = recording.readings.readings(inMeasurementRange: range)
                return .native(MeasurementAnalysis(samples, sampleInterval: detail.interval))
            }
            let analysis = await withTaskCancellationHandler { await calculation.value } onCancel: { calculation.cancel() }
            guard !Task.isCancelled, window.isVisible else { return }
            host.rootView = SelectionStatisticsView(range: range, detail: detail, usesWindowsCalculation: calculationChoice,
                                                    analysis: analysis)
        }
    }

    func close() {
        task?.cancel()
        window.close()
    }
}

private enum SelectionStatisticsResult {
    case native(MeasurementAnalysis)
    case windows(WindowsSelectionAnalysis?)
}

private struct SelectionStatisticsView: View {
    let range: ClosedRange<Double>
    let detail: RecordingDetail
    let usesWindowsCalculation: Binding<Bool>?
    let analysis: SelectionStatisticsResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(tr("\(decimal(range.lowerBound, digits: 4))–\(decimal(range.upperBound, digits: 4)) 秒"))
                .font(.headline)
            if let usesWindowsCalculation {
                Picker(tr("统计口径"), selection: usesWindowsCalculation) {
                    Text("Mac").tag(false)
                    Text("Windows 2.2.1.2").tag(true)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .fixedSize()
            }
            switch analysis {
            case .native(let result):
                if result.count == 0 {
                    Text(tr("这个区间没有采样点。"))
                } else {
                    let countLabel = detail == .blockValues ? tr("个块值") : tr("个采样点")
                    Text(tr("\(result.count.formatted()) \(countLabel) · 有效时间 \(decimal(result.effectiveDuration, digits: 6)) 秒"))
                        .foregroundStyle(.secondary)
                    readingsGrid(current: result.current, voltage: result.voltage, power: result.power)
                    totals(charge: result.charge, energy: result.energy, duration: result.duration, frequencyDigits: 3)
                    if detail == .blockValues {
                        Text(tr("峰值、电量及能量以已保留的块值估算。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            case .windows(let result?):
                let countLabel = result.usesBlockMeans ? tr("个块值") : tr("个采样点")
                Text(tr("\(result.count.formatted()) \(countLabel) · 覆盖时间 \(decimal(result.duration, digits: 7)) 秒"))
                    .foregroundStyle(.secondary)
                readingsGrid(current: result.current, voltage: result.voltage, power: result.power, windows: result)
                totals(charge: result.charge, energy: result.energy, duration: result.duration, frequencyDigits: 8)
            case .windows(nil):
                Text(tr("Windows 口径无法计算这个区间。"))
            case nil:
                ProgressView(tr("正在计算区间统计…")).controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .monospacedDigit()
        .padding(21)
        .frame(width: 530, height: 310, alignment: .topLeading)
    }

    private func readingsGrid(current: SignalStatistics, voltage: SignalStatistics, power: SignalStatistics,
                              windows: WindowsSelectionAnalysis? = nil) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
            GridRow { Text(tr("测量量")); Text(tr("最小")); Text(tr("平均")); Text(tr("峰值")) }.fontWeight(.medium)
            row(tr("电流（mA）"), current, average: windows?.currentAverage, peak: windows.map { max(0, $0.current.maximum) })
            row(tr("电压（V）"), voltage, average: windows?.voltageAverage, peak: windows.map { max(0, $0.voltage.maximum) })
            row(tr("功率（mW）"), power, average: windows?.averagePower)
        }
    }

    @ViewBuilder
    private func totals(charge: Double, energy: Double, duration: Double, frequencyDigits: Int) -> some View {
        Divider()
        Text(tr("电量 \(quantity(charge, unit: "mAh"))    能量 \(quantity(energy, unit: "mWh"))"))
        if duration > 0 {
            Text(tr("区间频率 \(decimal(1 / duration, digits: frequencyDigits)) Hz")).foregroundStyle(.secondary)
        }
    }

    private func row(_ label: String, _ values: SignalStatistics, average: Double?, peak: Double? = nil) -> some View {
        GridRow {
            Text(label)
            Text(decimal(values.minimum, digits: 3))
            Text(decimal(average ?? values.average, digits: 3))
            Text(decimal(peak ?? values.maximum, digits: 3))
        }
    }

    private func quantity(_ value: Double, unit: String) -> String {
        let display = DisplayQuantity(value, unit: unit, automatic: true)
        return "\(decimal(display.value ?? 0, digits: 3)) \(display.unit)"
    }

    private func decimal(_ value: Double, digits: Int) -> String {
        value.formatted(.number.precision(.fractionLength(0...digits)))
    }
}
