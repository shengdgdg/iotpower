import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum MonitorTheme: String, CaseIterable, Identifiable {
    case system = "跟随系统"
    case light = "浅色"
    case dark = "深色"

    var id: Self { self }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct MonitorSettings: View {
    @AppStorage("monitorTheme") private var theme = MonitorTheme.system
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.simplifiedChinese
    @AppStorage(WindowsLanguagePack.preferenceKey) private var windowsLanguageData = Data()
    @State private var languageError: String?
    @AppStorage("smoothLatestReading") private var smooth = false
    @AppStorage("readingAverageSeconds") private var averageSeconds = -1
    @AppStorage("showMetricUnits") private var automaticUnits = false
    @AppStorage("captureReadFirmwareVersion") private var readFirmwareVersion = true
    @AppStorage("showFirmwareVersionNotice") private var showFirmwareVersionNotice = true

    var body: some View {
        TabView {
            general.tabItem { Label(tr("通用"), systemImage: "gearshape") }
            WaveformSettings().tabItem { Label(tr("波形"), systemImage: "waveform.path") }
            ReadoutSettings().tabItem { Label(tr("读数"), systemImage: "123.rectangle") }
            BatteryCurveView().padding(22).tabItem { Label(tr("电池曲线"), systemImage: "battery.75") }
        }
        .frame(width: 535, height: 478)
        .preferredColorScheme(theme.colorScheme)
    }

    private var general: some View {
        ScrollView {
            Form {
                languageSettings
                Picker(tr("外观"), selection: $theme) {
                    ForEach(MonitorTheme.allCases) { Text(localizedLabel($0.rawValue)).tag($0) }
                }
                CaptureStorageSettings()
                Picker(tr("读数平均"), selection: Binding(get: { averageSeconds < 0 ? (smooth ? 1 : 0) : averageSeconds },
                                             set: { averageSeconds = $0 })) {
                    Text(tr("瞬时采样")).tag(0)
                    ForEach([1, 5, 10, 30, 60], id: \.self) { seconds in
                        Text(tr("最近 \(seconds) 秒")).tag(seconds)
                    }
                }
                Toggle(tr("电流和功率自动选择显示单位"), isOn: $automaticUnits)
                Toggle(tr("读取设备固件版本"), isOn: $readFirmwareVersion)
                Toggle(tr("提示低于参考版本的固件"), isOn: $showFirmwareVersionNotice)
                Button(tr("恢复通用默认设置"), action: reset)
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var languageSettings: some View {
        let pack = WindowsLanguagePack.decode(windowsLanguageData)
        Picker(tr("语言"), selection: $language) {
            ForEach(AppLanguage.allCases) { Text($0.name).tag($0) }
        }
        if language != AppLanguage.active {
            Text(tr("当前使用 \(AppLanguage.active.name)。下次启动时切换为 \(language.name)。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(tr("导入 Windows 语言…"), action: importLanguage)
                if pack != nil {
                    Button(tr("移除自定义语言")) {
                        windowsLanguageData = Data()
                        languageError = nil
                    }
                }
            }
            if let pack {
                Text(tr("\(pack.filename) 覆盖 \(pack.labels.count) 条文案。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if pack != WindowsLanguagePack.active {
                Text(tr("自定义语言变更将在下次启动时生效。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let languageError {
                Text(languageError).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func importLanguage() {
        let panel = NSOpenPanel()
        panel.title = tr("导入 Windows 语言")
        panel.allowedContentTypes = [UTType(filenameExtension: "xaml") ?? .xml]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            windowsLanguageData = try PropertyListEncoder().encode(WindowsLanguagePack.read(url))
            languageError = nil
        } catch {
            languageError = error.localizedDescription
        }
    }

    private func reset() {
        theme = .system
        language = .simplifiedChinese
        windowsLanguageData = Data()
        languageError = nil
        smooth = false
        averageSeconds = 0
        automaticUnits = false
        readFirmwareVersion = true
        showFirmwareVersionNotice = true
        for key in ["captureCache", "captureSimplify", "captureMemoryAutoSave", CaptureOptions.segmentSecondsKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

struct ReadoutPreferences: DynamicProperty {
    @AppStorage("showMeasurementPanel") var showPanel = false
    @AppStorage("readoutUseCurrentColor") var useCurrentColor = false
    @AppStorage("readoutUseVoltageColor") var useVoltageColor = false
    @AppStorage("readoutCurrentColor") var currentColor = "0084FF"
    @AppStorage("readoutVoltageColor") var voltageColor = "D13671"

    func color(for signal: Signal) -> Color? {
        switch signal {
        case .current: return useCurrentColor ? WaveformColor.color(currentColor) : nil
        case .voltage: return useVoltageColor ? WaveformColor.color(voltageColor) : nil
        case .power: return nil
        }
    }

    func reset() {
        showPanel = false
        useCurrentColor = false
        useVoltageColor = false
        currentColor = "0084FF"
        voltageColor = "D13671"
    }
}

private struct ReadoutSettings: View {
    private var preferences = ReadoutPreferences()

    var body: some View {
        Form {
            Toggle(tr("显示读数浮窗"), isOn: preferences.$showPanel)
            Toggle(tr("自定义电流读数颜色"), isOn: preferences.$useCurrentColor)
            StoredColorPicker(tr("电流数字"), hex: preferences.$currentColor).disabled(!preferences.useCurrentColor)
            Toggle(tr("自定义电压读数颜色"), isOn: preferences.$useVoltageColor)
            StoredColorPicker(tr("电压数字"), hex: preferences.$voltageColor).disabled(!preferences.useVoltageColor)
            Button(tr("恢复读数默认设置"), action: preferences.reset)
        }
        .padding(22)
    }
}

struct CaptureStorageSettings: View {
    @AppStorage(CaptureOptions.segmentSecondsKey) private var seconds = CaptureOptions.defaultSegmentSeconds
    @AppStorage("captureCache") private var cache = CaptureCache.disk
    @AppStorage("captureMemoryAutoSave") private var memoryAutoSave = true
    @AppStorage("captureSimplify") private var simplify = false
    @State private var invalidSegmentInput: String?
    @FocusState private var editingSegmentSeconds: Bool

    private var segmentInput: Binding<String> {
        Binding(get: {
            invalidSegmentInput ?? String(CaptureOptions.configuredSegmentSeconds(seconds))
        }, set: { text in
            if let value = CaptureOptions.parseSegmentSeconds(text) {
                seconds = value
                invalidSegmentInput = nil
            } else {
                invalidSegmentInput = text
            }
        })
    }

    var body: some View {
        Picker(tr("采集缓存"), selection: $cache) {
            ForEach(CaptureCache.allCases) { Text(localizedLabel($0.rawValue)).tag($0) }
        }
        if cache == .memory {
            Toggle(tr("内存缓存自动保存"), isOn: $memoryAutoSave)
            Text(tr("停止时，当前段留在内存中，可手动导出。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        LabeledContent(tr("自动保存分段")) {
            HStack(spacing: 6) {
                TextField(tr("分段秒数"), text: segmentInput)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 88)
                    .focused($editingSegmentSeconds)
                Text(tr("秒")).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
        .disabled(cache == .memory && !memoryAutoSave)
        .onChange(of: editingSegmentSeconds) { editing in
            if !editing { invalidSegmentInput = nil }
        }
        if invalidSegmentInput != nil, editingSegmentSeconds {
            Text(tr("请输入有效的正整数秒数。"))
                .font(.caption)
                .foregroundStyle(.red)
        }
        Toggle(tr("简化记录（只保存块平均值）"), isOn: $simplify)
    }
}

struct DisplayMeasurement: Equatable {
    let current: Double
    let voltage: Double
    let power: Double

    init?(latest: Reading?, blocks: [Reading], averageSeconds: Int) {
        guard let last = latest else { return nil }
        if averageSeconds > 0, let block = blocks.last {
            let trailing = blocks.readings(in: (block.time - Double(averageSeconds))...block.time)
            let count = Double(trailing.count)
            current = trailing.reduce(0) { $0 + $1.current / count }
            voltage = trailing.reduce(0) { $0 + $1.voltage / count }
            power = voltage * current
        } else {
            current = last.current
            voltage = last.voltage
            power = last.power
        }
    }
}

enum TotalQuantity: String, CaseIterable, Identifiable {
    case energy = "能量"
    case charge = "电量"

    var id: Self { self }
    var baseUnit: String { self == .energy ? "Wh" : "Ah" }
}

struct DisplayQuantity {
    let value: Double?
    let unit: String

    init(_ value: Double?, unit: String, automatic: Bool) {
        if automatic, unit.hasPrefix("m"), let value {
            if abs(value) >= 1000 {
                self.value = value / 1000
                self.unit = String(unit.dropFirst())
                return
            }
            if abs(value) < 1 {
                self.value = value * 1000
                self.unit = "µ" + unit.dropFirst()
                return
            }
        }
        self.value = value
        self.unit = unit
    }
}

@MainActor
final class MeasurementPanel: NSObject, NSWindowDelegate {
    private let window: NSPanel
    private let host: NSHostingController<PanelReadings>
    private let onUserClose: () -> Void

    init(onUserClose: @escaping () -> Void) {
        self.onUserClose = onUserClose
        host = NSHostingController(rootView: PanelReadings(reading: nil, automaticUnits: false))
        window = ReadoutPanelWindow(contentRect: NSRect(origin: .zero, size: ReadoutPanelWindow.baseContentSize),
                                    styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        super.init()
        window.title = tr("IOTPower 读数")
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.contentViewController = host
        window.setContentSize(ReadoutPanelWindow.baseContentSize)
        window.center()
    }

    func show(_ reading: DisplayMeasurement?, automaticUnits: Bool) {
        update(reading, automaticUnits: automaticUnits)
        window.orderFront(nil)
    }

    func update(_ reading: DisplayMeasurement?, automaticUnits: Bool) {
        guard host.rootView.reading != reading || host.rootView.automaticUnits != automaticUnits else { return }
        host.rootView = PanelReadings(reading: reading, automaticUnits: automaticUnits)
    }

    func close() { window.close() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onUserClose()
        return true
    }
}

private final class ReadoutPanelWindow: NSPanel {
    static let baseContentSize = NSSize(width: 270, height: 118)

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .scrollWheel, let contentView,
              contentView.bounds.contains(contentView.convert(event.locationInWindow, from: nil)) else {
            super.sendEvent(event)
            return
        }
        let delta = event.scrollingDeltaY
        guard event.momentumPhase.isEmpty, delta.isFinite, delta != 0 else { return }
        let steps = event.hasPreciseScrollingDeltas ? delta / 24 : (delta > 0 ? 1 : -1)
        zoom(by: pow(1.1, steps))
    }

    private func zoom(by factor: CGFloat) {
        guard let available = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let base = Self.baseContentSize
        let availableContent = contentRect(forFrameRect: available)
        let maximum = min(availableContent.width / base.width, availableContent.height / base.height)
        guard maximum > 0 else { return }
        let minimum = min(maximum, 200 / base.width)
        let current = contentRect(forFrameRect: frame).width / base.width
        let scale = min(maximum, max(minimum, current * factor))
        guard scale != current else { return }
        let size = NSSize(width: base.width * scale, height: base.height * scale)
        var target = frameRect(forContentRect: NSRect(origin: .zero, size: size))
        target.origin.x = min(max(frame.minX, available.minX), available.maxX - target.width)
        target.origin.y = min(max(frame.maxY - target.height, available.minY), available.maxY - target.height)
        setFrame(target, display: true)
    }
}

private struct PanelReadings: View {
    let reading: DisplayMeasurement?
    let automaticUnits: Bool
    @AppStorage("monitorTheme") private var theme = MonitorTheme.system
    private var preferences = ReadoutPreferences()

    var body: some View {
        let base = ReadoutPanelWindow.baseContentSize
        GeometryReader { geometry in
            let scale = min(geometry.size.width / base.width, geometry.size.height / base.height)
            Grid(alignment: .leading, horizontalSpacing: 16 * scale, verticalSpacing: 9 * scale) {
                row(.current, reading?.current)
                row(.voltage, reading?.voltage)
                row(.power, reading?.power)
            }
            .font(.system(size: NSFont.systemFontSize * scale))
            .monospacedDigit()
            .padding(18 * scale)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .preferredColorScheme(theme.colorScheme)
    }

    private func row(_ signal: Signal, _ number: Double?) -> some View {
        let display = DisplayQuantity(number, unit: signal.unit, automatic: automaticUnits)
        return GridRow {
            Text(localizedLabel(signal.rawValue)).foregroundStyle(.secondary)
            Text(display.value?.formatted(.number.precision(.fractionLength(3))) ?? "—")
                .fontWeight(.semibold)
                .foregroundStyle(preferences.color(for: signal) ?? Color.primary)
            Text(display.unit).foregroundStyle(.secondary)
        }
    }
}
