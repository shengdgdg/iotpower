import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
enum IOTPowerLauncher {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        guard arguments.first == "--cli" else {
            IOTPowerApp.main()
            return
        }
        Task { exit(await IOTPowerCLI.run(Array(arguments.dropFirst()))) }
        dispatchMain()
    }
}

struct IOTPowerApp: App {
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(IOTPowerApplicationDelegate.self) private var delegate
    @StateObject private var diagnostics = CaptureDiagnostics()

    var body: some Scene {
        Window("IOTPower", id: "monitor") {
            MonitorView()
                .environmentObject(diagnostics)
                .environment(\.locale, AppLanguage.active.locale)
                .frame(minWidth: 760, minHeight: 540)
        }
        .defaultSize(width: 1050, height: 680)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(tr("本地诊断…")) { openWindow(id: "diagnostics") }
            }
            MonitorCommands()
        }
        Window(tr("IOTPower 本地诊断"), id: "diagnostics") {
            CaptureDiagnosticsView()
                .environmentObject(diagnostics)
                .environment(\.locale, AppLanguage.active.locale)
        }
        .defaultSize(width: 730, height: 480)
        Settings { MonitorSettings().environment(\.locale, AppLanguage.active.locale) }
    }
}

@MainActor
final class IOTPowerApplicationDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        FirmwareUpgradeActivity.isRunning ? .terminateCancel : .terminateNow
    }
}

private struct MonitorMenuActions {
    var openRecording: (() -> Void)?
    var showQuickStart: () -> Void
}

private struct MonitorMenuKey: FocusedValueKey {
    typealias Value = MonitorMenuActions
}

private extension FocusedValues {
    var monitorMenus: MonitorMenuActions? {
        get { self[MonitorMenuKey.self] }
        set { self[MonitorMenuKey.self] = newValue }
    }
}

private struct MonitorCommands: Commands {
    @FocusedValue(\.monitorMenus) private var actions

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button(tr("打开记录…")) { actions?.openRecording?() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(actions?.openRecording == nil)
        }
        CommandGroup(replacing: .help) {
            Button(tr("快速入门…")) { actions?.showQuickStart() }.disabled(actions == nil)
            Divider()
            Link(tr("合宙仪表官网"), destination: URL(string: "https://hezhouyibiao.com/")!)
            Link(tr("原版波形分享网站"), destination: URL(string: "https://mcupk.com/")!)
        }
    }
}

private enum RecordingFormat {
    case iotpl, windowsCSV, csv

    var type: UTType {
        self == .iotpl ? UTType(importedAs: "local.iotpower.recording") : .commaSeparatedText
    }

    var fileExtension: String { self == .iotpl ? "iotpl" : "csv" }

    func write(_ recording: Recording, to url: URL) throws {
        switch self {
        case .iotpl: try recording.writeIOTPL(to: url)
        case .windowsCSV: try recording.writeWindowsCSV(to: url)
        case .csv: try recording.writeCSV(to: url)
        }
    }
}

private enum AnalysisDialog: String, Identifiable {
    case range = "选择时间区间"
    case axis = "固定纵轴"
    case reference = "电流参考线"
    case chartImage = "导出波形 PNG"
    case pdf = "导出功耗报告"

    var id: Self { self }
}

struct MonitorView: View {
    @EnvironmentObject private var diagnostics: CaptureDiagnostics
    private static let historyWindow = 10.0
    @State private var recording: Recording?
    @State private var recordingSummary: RecordingSummary?
    @State private var completedTotals: BlockTotals?
    @State private var signal: Signal = .current
    @State private var span: Double = 0
    @State private var position: Double = 1
    @State private var busy = false
    @State private var error: String?
    @State private var showDevices = false
    @State private var scanning = false
    @State private var devices: [USBDevice] = []
    @State private var selectedDevice: USBDevice?
    @State private var capture: Task<Void, Never>?
    @State private var captureControl: CaptureControl?
    @State private var captureStopTimer: Task<Void, Never>?
    @State private var captureStopRule = CaptureStopRule()
    @State private var showCaptureStopRule = false
    @State private var showInstrumentStatus = false
    @State private var batteryCurveRequest: BatteryCurveRequest?
    @State private var instrumentStatus: InstrumentOutputStatus?
    @State private var instrumentStatusLoading = false
    @State private var instrumentStatusTimedOut = false
    @State private var instrumentStatusWriting = false
    @State private var instrumentStatusMessage: String?
    @State private var instrumentOutputChange: UUID?
    @State private var instrumentStatusTask: Task<Void, Never>?
    @State private var activeDetail = RecordingDetail.raw
    @State private var latestCapture: CaptureUpdate?
    @State private var pausedCapture: CaptureUpdate?
    @State private var captureHistory: Recording?
    @State private var loadedHistoryRange: ClosedRange<Double>?
    @State private var requestedHistoryRange: ClosedRange<Double>?
    @State private var seekTask: Task<Void, Never>?
    @State private var statisticsTask: Task<Void, Never>?
    @State private var droppedFrames: UInt64 = 0
    @State private var captureStatus: ConnectionStatus?
    @State private var selection: ClosedRange<Double>?
    @State private var selectionEndpoint = SelectionEndpoint.end
    @State private var zoomRange: ClosedRange<Double>?
    @State private var axes: [Signal: WaveformAxis] = [:]
    @State private var fixedBounds: [Signal: ClosedRange<Double>] = [:]
    @State private var reference: Double?
    @State private var cursor: Double?
    @State private var analysisDialog: AnalysisDialog?
    @State private var firstInput = ""
    @State private var secondInput = ""
    @State private var reportProduct = ""
    @State private var reportWaveforms = false
    @State private var reportUsesWindowsCalculation = false
    @State private var validationError: String?
    @State private var copiedChart = false
    @State private var confirmClear = false
    @State private var showHistory = false
    @State private var showScripts = false
    @State private var showQuickStart = false
    @State private var pointTime: String?
    @State private var firmwareMaintenance: FirmwareMaintenanceRequest?
    @State private var cloudScreenshots: CloudScreenshotRequest?
    @State private var showTCP = false
    @State private var showSerial = false
    @State private var serialPorts: [SerialPort] = []
    @State private var selectedSerialPort: SerialPort?
    @State private var tcpAddress = ""
    @State private var tcpInputError: String?
    @AppStorage("lastTCPAddress") private var lastTCPAddress = ""
    @AppStorage("hasOpenedQuickStart") private var hasOpenedQuickStart = false
    @State private var history: [CaptureHistorySession] = []
    @State private var selectedHistory: CaptureHistorySession?
    @State private var historyStart = ""
    @State private var historyEnd = ""
    @State private var historyRangeError: String?
    @AppStorage(CaptureOptions.segmentSecondsKey) private var segmentSeconds = CaptureOptions.defaultSegmentSeconds
    @AppStorage("captureCache") private var captureCache = CaptureCache.disk
    @AppStorage("captureMemoryAutoSave") private var memoryAutoSave = true
    @AppStorage("captureSimplify") private var simplifyCapture = false
    @AppStorage("captureReadFirmwareVersion") private var readFirmwareVersion = true
    @AppStorage("showFirmwareVersionNotice") private var showFirmwareVersionNotice = true
    @AppStorage("monitorTheme") private var theme = MonitorTheme.system
    @AppStorage("smoothLatestReading") private var smoothLatest = false
    @AppStorage("readingAverageSeconds") private var readingAverageSeconds = -1
    @AppStorage("showMetricUnits") private var automaticUnits = false
    @AppStorage("totalQuantity") private var totalQuantity = TotalQuantity.energy
    @State private var measurementPanel: MeasurementPanel?
    @State private var statisticsPanel: SelectionStatisticsPanel?
    private var waveformPreferences = WaveformPreferences()
    private var readoutPreferences = ReadoutPreferences()

    private struct ConnectionStatus {
        let name: String
        let identity: CaptureIdentity
        let cloudConnectionName: String?
        var phase = CaptureConnectionPhase.connecting
        var receivedSamples = false
        var firmwareVersion: String?
        var resultCounts: String?
        var closingOutput = false
        var outputShutdown: InstrumentOutputShutdown?

        var title: String {
            let status = phase == .stopping && closingOutput ? tr("正在关闭输出并读取状态") : localizedLabel(phase.rawValue)
            return tr("\(status) · \(localizedLabel(identity.transport.rawValue)) · \(name)")
        }
    }

    private struct FirmwareMaintenanceRequest: Identifiable {
        let id = UUID()
        let instrument: Recording.Instrument?
    }

    private struct BatteryCurveRequest: Identifiable {
        let id = UUID()
        let control: CaptureControl
    }

    private struct CloudScreenshotRequest: Identifiable {
        let id = UUID()
        let connectionName: String
        let snapshot: CloudScreenshotSnapshot?
        let control: CaptureControl?
    }

    private var canCaptureCloudScreenshot: Bool {
        captureControl != nil && (captureStatus?.phase == .waitingForSamples || captureStatus?.phase == .receiving)
    }

    private var displayPaused: Bool { pausedCapture != nil }
    private let selectionTimeFormat = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(4))
    private var verticalAxis: WaveformAxis { axes[signal] ?? waveformPreferences.axis }
    private var axisBounds: ClosedRange<Double> { fixedBounds[signal] ?? waveformPreferences.fixedBounds }
    private var displayedCapture: CaptureUpdate? { pausedCapture ?? latestCapture }
    private var averageSeconds: Int { readingAverageSeconds < 0 ? (smoothLatest ? 1 : 0) : readingAverageSeconds }
    private var displayedRecording: Recording? {
        if capture == nil { return recording }
        if let captureHistory { return captureHistory }
        guard let displayedCapture, !displayedCapture.readings.isEmpty else { return nil }
        return Recording(name: captureStatus?.name ?? "IoT Power", readings: displayedCapture.readings,
                         startTicks: displayedCapture.startTicks, detail: activeDetail)
    }

    private var latestMeasurement: DisplayMeasurement? {
        let blocks = capture == nil ? recordingSummary?.recentBlocks : displayedCapture?.recentBlocks
        let latest = capture == nil ? recording?.readings.last : displayedCapture?.readings.last
        return DisplayMeasurement(latest: latest, blocks: blocks ?? [], averageSeconds: averageSeconds)
    }

    private var firmwareInstrument: Recording.Instrument? {
        if capture == nil { return recording?.instrument }
        guard let status = captureStatus, let model = status.identity.model else { return nil }
        return Recording.Instrument(model: model, firmwareVersion: status.firmwareVersion)
    }

    private var scriptInstrument: LuaInstrumentSession? {
        guard let control = captureControl, let status = captureStatus,
              status.phase == .waitingForSamples || status.phase == .receiving,
              let model = status.identity.model else { return nil }
        return LuaInstrumentSession(model: model, capture: control)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            firmwareVersionNotice
            if let displayed = displayedRecording {
                dashboard(displayed)
            } else {
                emptyView
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(theme.colorScheme)
        .onAppear { updateMeasurementPanelVisibility(readoutPreferences.showPanel) }
        .onChange(of: readoutPreferences.showPanel) { updateMeasurementPanelVisibility($0) }
        .onChange(of: latestMeasurement) { measurementPanel?.update($0, automaticUnits: automaticUnits) }
        .onChange(of: automaticUnits) { measurementPanel?.update(latestMeasurement, automaticUnits: $0) }
        .onDisappear { measurementPanel?.close(); statisticsPanel?.close(); seekTask?.cancel(); statisticsTask?.cancel() }
        .alert(tr("无法完成操作"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(tr("好"), role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .sheet(isPresented: $showDevices) { devicePicker }
        .sheet(isPresented: $showHistory) { historyPicker }
        .sheet(isPresented: $showScripts) {
            ScriptWorkbench(recording: capture == nil ? recording : nil, instrument: scriptInstrument)
        }
        .sheet(isPresented: $showQuickStart, onDismiss: { hasOpenedQuickStart = true }) {
            QuickStartView(openExample: displayedRecording == nil && capture == nil && !busy ? {
                showDemo()
                showQuickStart = false
            } : nil)
        }
        .alert(tr("采样时间"), isPresented: Binding(get: { pointTime != nil }, set: { if !$0 { pointTime = nil } })) {
            Button(tr("好"), role: .cancel) { pointTime = nil }
        } message: { Text(pointTime ?? "") }
        .sheet(item: $firmwareMaintenance) { request in
            FirmwareMaintenanceView(instrument: request.instrument)
        }
        .sheet(item: $cloudScreenshots) { request in
            CloudScreenshotView(connectionName: request.connectionName, snapshot: request.snapshot) {
                canCaptureCloudScreenshot && captureControl === request.control
            }
        }
        .sheet(isPresented: $showTCP) { tcpPicker }
        .sheet(isPresented: $showSerial) { serialPicker }
        .sheet(isPresented: $showCaptureStopRule) {
            CaptureStopRuleSheet(rule: captureStopRule,
                                 shutsDownOutput: captureStatus?.identity.model?.supportsAutomaticOutputShutdown == true,
                                 apply: applyCaptureStopRule)
        }
        .sheet(isPresented: $showInstrumentStatus, onDismiss: { instrumentStatusTask?.cancel() }) {
            if let model = captureStatus?.identity.model {
                InstrumentStatusView(model: model, status: $instrumentStatus, loading: $instrumentStatusLoading,
                                     timedOut: $instrumentStatusTimedOut, writing: $instrumentStatusWriting,
                                     message: $instrumentStatusMessage, refresh: refreshInstrumentStatus, apply: applyInstrumentOutput)
            }
        }
        .sheet(item: $batteryCurveRequest) { request in ProBatteryCurveSheet(control: request.control) }
        .sheet(item: $analysisDialog) { item in
            analysisSheet(item)
        }
        .confirmationDialog(tr("清空当前记录？"), isPresented: $confirmClear) {
            Button(tr("清空记录"), role: .destructive, action: clearRecording)
            Button(tr("取消"), role: .cancel) {}
        } message: {
            Text(capture == nil ? tr("当前窗口里的记录将关闭。") : tr("采集会继续，波形与累计从零开始。已经写盘的分段可从历史打开。"))
        }
        .onChange(of: span) { newWidth in
            guard let bounds = pausedCapture?.historyBounds else { zoomRange = nil; return }
            let current = requestedHistoryRange ?? zoomRange ?? liveWindow(in: bounds)
            let center = (current.lowerBound + current.upperBound) / 2
            let half = newWidth / 2
            navigate(to: WaveformNavigation.viewport((center - half)...(center + half), within: bounds))
        }
        .onChange(of: selection) { selected in
            if let selected, statisticsPanel?.isVisible == true, let displayedRecording {
                showStatistics(displayedRecording, range: selected)
            } else if selected == nil {
                selectionEndpoint = .end
                statisticsPanel?.close()
            }
        }
        .onOpenURL { load($0) }
        .focusedSceneValue(\.monitorMenus, MonitorMenuActions(openRecording: busy || capture != nil ? nil : chooseRecording,
                                                             showQuickStart: { showQuickStart = true }))
        .dropDestination(for: URL.self) { urls, _ in
            guard !busy, capture == nil, urls.count == 1, let url = urls.first, Recording.canOpen(url) else { return false }
            load(url)
            return true
        }
        .task {
            if CommandLine.arguments.contains("--demo"), recording == nil {
                showDemo()
            }
        }
    }

    private func updateMeasurementPanelVisibility(_ visible: Bool) {
        guard visible else { measurementPanel?.close(); return }
        if measurementPanel == nil {
            let visibility = readoutPreferences.$showPanel
            measurementPanel = MeasurementPanel(onUserClose: { visibility.wrappedValue = false })
        }
        measurementPanel?.show(latestMeasurement, automaticUnits: automaticUnits)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.path")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .font(.system(size: 21, weight: .semibold))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("IOTPower").font(.system(size: 16, weight: .semibold))
                Text(captureStatus?.title ?? recording?.name ?? tr("采样工作台"))
                    .foregroundStyle(.secondary)
                    .font(.caption)
                    .lineLimit(1)
                if let counts = captureStatus?.resultCounts {
                    Text(counts).foregroundStyle(.secondary).font(.caption2.monospacedDigit()).lineLimit(1)
                }
                if let shutdown = captureStatus?.outputShutdown {
                    Text(shutdown.warning == nil ? tr("仪表已确认输出关闭") : tr("输出关闭待核对"))
                        .foregroundStyle(.secondary).font(.caption2).help(shutdown.description)
                }
            }
            Spacer()
            if busy {
                ProgressView().controlSize(.small).accessibilityLabel(tr("正在处理记录"))
            }
            if let capture {
                if captureStatus?.identity.model != nil {
                    Button {
                        showInstrumentStatus = true
                        refreshInstrumentStatus()
                    } label: {
                        Label(tr("仪表状态…"), systemImage: "gauge.with.dots.needle.50percent")
                    }
                    .disabled(captureStatus?.phase == .connecting || captureStatus?.phase == .stopping)
                }
                if captureStatus?.identity.model == .pro, let control = captureControl {
                    Button {
                        batteryCurveRequest = BatteryCurveRequest(control: control)
                    } label: {
                        Label(tr("电池曲线…"), systemImage: "battery.75").labelStyle(.iconOnly)
                    }
                    .help(tr("电池曲线…"))
                    .disabled(captureStatus?.phase == .connecting || captureStatus?.phase == .stopping)
                }
                Button {
                    showCaptureStopRule = true
                } label: {
                    Label(captureStopRule.enabled ? tr("自动停止已启用") : tr("自动停止…"), systemImage: "timer")
                }
                .disabled(captureStatus?.phase == .stopping)
                Button {
                    guard captureControl?.automaticStopRequested != true else { return }
                    captureStatus?.phase = .stopping
                    captureStopTimer?.cancel()
                    capture.cancel()
                } label: {
                    Label(captureStatus?.phase == .connecting ? tr("取消连接") : tr("停止采集"), systemImage: "stop.circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(captureStatus?.phase == .stopping)
            } else {
                Menu {
                    Button(tr("USB 设备…"), action: chooseDevice)
                    Button(tr("V1 串口…"), action: chooseSerial)
                    Button(tr("TCP 设备…"), action: chooseTCP)
                    Divider()
                    Button(tr("固件与开机画面…"), action: openFirmwareMaintenance)
                } label: {
                    Label(tr("连接"), systemImage: "cable.connector")
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
            }
            Button(action: chooseRecording) {
                Label(tr("打开记录"), systemImage: "folder")
            }
            .disabled(busy || capture != nil)
            Button(action: browseHistory) {
                Label(tr("历史"), systemImage: "clock.arrow.circlepath")
            }
            .disabled(busy || capture != nil)
            Button {
                showScripts = true
            } label: {
                Label(tr("脚本"), systemImage: "chevron.left.forwardslash.chevron.right")
            }
            .disabled(busy || (capture != nil && scriptInstrument == nil))
            Menu {
                Group {
                    Button(tr("IOTPower 记录 (.iotpl)")) { exportRecording(.iotpl) }
                    Button("Windows CSV") { exportRecording(.windowsCSV) }
                    Button(tr("逐点 CSV")) { exportRecording(.csv) }
                    Button(tr("Windows 自执行记录…"), action: exportWindowsExecutable)
                    Divider()
                    Button(tr("波形 PNG…")) { openAnalysisDialog(.chartImage) }
                    Button(tr("PDF 报告…")) { openAnalysisDialog(.pdf) }
                    Button(tr("当前窗口截图…"), action: exportWindow)
                }
                .disabled(recording == nil || capture != nil)
                Divider()
                Button(tr("云截图…"), action: openCloudScreenshots)
            } label: {
                Label(tr("导出"), systemImage: "square.and.arrow.up")
            }
            .disabled(busy)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var firmwareVersionNotice: some View {
        if showFirmwareVersionNotice, let instrument = firmwareInstrument,
           let installed = instrument.firmwareVersion, let reference = instrument.model.embeddedFirmwareVersion,
           FirmwareVersionStatus.compare(installed, to: reference) == .older {
            HStack(spacing: 12) {
                Label(tr("\(capture == nil ? tr("记录中的 ") : "")\(instrument.model.rawValue) 固件 \(installed) 低于参考版本 \(reference)"),
                      systemImage: "info.circle")
                    .font(.callout)
                Spacer()
                Button(tr("查看固件预检…"), action: openFirmwareMaintenance)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor))
            Divider()
        }
    }

    private func openFirmwareMaintenance() {
        firmwareMaintenance = FirmwareMaintenanceRequest(instrument: firmwareInstrument)
    }

    private var emptyView: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.path")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text(capture == nil ? tr("开始采集或打开记录") : tr("正在等待设备数据"))
                .font(.title2.weight(.semibold))
            Text(capture == nil ? tr("连接仪表，或打开 .iotlog、.iotpl、.iotps、.csv 和带记录的 .exe。") : tr("正在等待首个有效采样帧。"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if capture == nil {
                HStack(spacing: 12) {
                    Button(tr("打开记录…"), action: chooseRecording)
                    Button(tr("查看演示"), action: showDemo)
                    if !hasOpenedQuickStart { Button(tr("快速入门…")) { showQuickStart = true } }
                }
                .disabled(busy)
                .controlSize(.large)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func dashboard(_ recording: Recording) -> some View {
        let waveform = Waveform(recording.readings, signal: signal, duration: span == 0 ? nil : span,
                                position: position, range: zoomRange, sampleInterval: recording.detail.interval)
        let peaks = capture == nil ? recordingSummary?.peaks : displayedCapture?.peaks
        let globalMaximum = verticalAxis == .maximum ? peaks?[signal].map(signal.value) : nil
        let latest = displayedCapture?.readings.last ?? recording.readings.last
        let displayed = latestMeasurement
        let duration = max(0, (latest?.time ?? 0) - (recording.readings.first?.time ?? 0))
        func readingTitle(_ signal: Signal) -> String {
            let label = localizedLabel(signal.rawValue)
            if averageSeconds > 0 { return tr("最近 \(averageSeconds) 秒\(label)") }
            return recording.detail == .blockValues ? tr("最后块值\(label)") : tr("最后采样\(label)")
        }

        return VStack(spacing: 16) {
            HStack(spacing: 0) {
                metric(readingTitle(.current), displayed?.current, "mA",
                       color: readoutPreferences.color(for: .current), emphasized: signal == .current)
                Divider().frame(height: 44)
                metric(readingTitle(.voltage), displayed?.voltage, "V",
                       color: readoutPreferences.color(for: .voltage), emphasized: signal == .voltage)
                    .padding(.leading, 20)
                Divider().frame(height: 44)
                metric(readingTitle(.power), displayed?.power, "mW", emphasized: signal == .power)
                    .padding(.leading, 20)
                Divider().frame(height: 44)
                metric(tr("记录时长"), latest?.time ?? duration, "s").padding(.leading, 20)
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 20)
            .background(panel)

            cumulativeReadout

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(captureHistory == nil ? tr("采样波形") : tr("本次采集回看")).font(.headline)
                        Text(tr("\(localizedLabel(signal.rawValue))（\(signal.unit)） · \(recording.detail.label)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let selection {
                            Text(tr("选区 \(selection.lowerBound.formatted(selectionTimeFormat))–\(selection.upperBound.formatted(selectionTimeFormat)) 秒"))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 12)
                    if requestedHistoryRange != nil {
                        ProgressView().controlSize(.small).accessibilityLabel(tr("正在读取采集历史"))
                    }
                    Picker(tr("测量量"), selection: $signal) {
                        ForEach(Signal.allCases) { Text(localizedLabel($0.rawValue)).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 190)
                    Picker(tr("时间范围"), selection: $span) {
                        if !displayPaused { Text(tr("全程")).tag(0.0) }
                        Text(tr("10 秒")).tag(10.0)
                        Text(tr("1 秒")).tag(1.0)
                        Text(tr("100 毫秒")).tag(0.1)
                        Text(tr("10 毫秒")).tag(0.01)
                    }
                    .labelsHidden()
                    .frame(width: 100)
                    .disabled(capture != nil && !displayPaused)
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 8)

                WaveformView(waveform: waveform, axis: verticalAxis, fixedBounds: axisBounds,
                             globalMaximum: globalMaximum, reference: reference, cursor: cursor,
                             selection: capture == nil || displayPaused ? $selection : nil,
                             style: waveformPreferences.style(for: signal)) { action, time in
                    performWaveformAction(action, at: time, waveform: waveform, recording: recording)
                }
                    .frame(minHeight: 145)
                    .padding(.trailing, 6)

                if capture == nil || displayPaused {
                    waveformNavigation(recording, viewport: waveform.bounds)
                }

                Divider()
                analysisToolbar(recording, waveform: waveform)
                Divider()
                HStack(spacing: 18) {
                    Text(tr("可见范围")).fontWeight(.medium)
                    Text(tr("最小 \(number(waveform.visible.isEmpty ? nil : waveform.low))"))
                    Text(tr("平均 \(number(waveform.visible.isEmpty ? nil : waveform.average))"))
                    Text(tr("峰值 \(number(waveform.visible.isEmpty ? nil : waveform.high)) \(signal.unit)"))
                    Spacer()
                    if let cursor {
                        Text(tr("游标 \(cursor.formatted(.number.precision(.fractionLength(4)))) s"))
                    }
                    if droppedFrames > 0 {
                        Text(tr("丢失 \(droppedFrames.formatted()) 帧"))
                    }
                    if recording.detail == .blockValues {
                        if capture == nil {
                            Text(tr("\(waveform.visible.count.formatted()) / \(recording.readings.count.formatted()) 个块值"))
                        } else {
                            Text(tr("显示 \(waveform.visible.count.formatted()) 块 · 接收 \((latestCapture?.count ?? 0).formatted()) 点"))
                        }
                    } else {
                        let total = capture == nil ? recording.readings.count : (latestCapture?.count ?? 0)
                        Text(tr("\(waveform.visible.count.formatted()) / \(total.formatted()) 个采样点"))
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .background(panel)
        }
        .padding(20)
    }

    private func waveformNavigation(_ recording: Recording, viewport: ClosedRange<Double>) -> some View {
        let bounds = pausedCapture?.historyBounds ?? timeBounds(recording)
        let target = requestedHistoryRange ?? viewport
        let width = min(target.upperBound - target.lowerBound, bounds.upperBound - bounds.lowerBound)
        let travel = bounds.upperBound - bounds.lowerBound - width
        return HStack(spacing: 8) {
            Button(tr("缩小波形"), systemImage: "minus.magnifyingglass") {
                let scale = displayPaused ? min(2, Self.historyWindow / max(width, 0.001)) : 2
                navigate(to: WaveformNavigation.viewport(target, within: bounds, scale: scale))
            }.keyboardShortcut("-", modifiers: .command).help(tr("缩小波形（⌘−）"))
            Button(tr("放大波形"), systemImage: "plus.magnifyingglass") {
                navigate(to: WaveformNavigation.viewport(target, within: bounds, scale: 0.5))
            }.keyboardShortcut("=", modifiers: .command).help(tr("放大波形（⌘=）"))
            Button(tr("向前平移"), systemImage: "chevron.left") {
                navigate(to: WaveformNavigation.viewport(target, within: bounds, shift: -0.25))
            }.keyboardShortcut(.leftArrow, modifiers: [.shift, .option]).disabled(travel <= 0)
            Button(tr("向后平移"), systemImage: "chevron.right") {
                navigate(to: WaveformNavigation.viewport(target, within: bounds, shift: 0.25))
            }.keyboardShortcut(.rightArrow, modifiers: [.shift, .option]).disabled(travel <= 0)
            Slider(value: Binding(get: {
                travel > 0 ? min(1, max(0, (target.lowerBound - bounds.lowerBound) / travel)) : 0
            }, set: { fraction in
                let lower = bounds.lowerBound + fraction * travel
                navigate(to: lower...min(bounds.upperBound, lower + width))
            })) { Text(displayPaused ? tr("回看时间") : tr("时间位置")) }
            .disabled(travel <= 0)
            if let selection {
                Picker(tr("调整选区端点"), selection: $selectionEndpoint) {
                    ForEach(SelectionEndpoint.allCases) { Text(localizedLabel($0.rawValue)).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 106)
                Button(tr("端点提前 1 毫秒"), systemImage: "arrow.left.to.line") {
                    moveSelection(selection, by: -0.001, within: bounds, viewport: viewport)
                }.keyboardShortcut(.leftArrow, modifiers: .option).help(tr("端点提前 1 毫秒（⌥←）"))
                Button(tr("端点延后 1 毫秒"), systemImage: "arrow.right.to.line") {
                    moveSelection(selection, by: 0.001, within: bounds, viewport: viewport)
                }.keyboardShortcut(.rightArrow, modifiers: .option).help(tr("端点延后 1 毫秒（⌥→）"))
            }
        }
        .labelStyle(.iconOnly)
        .controlSize(.small)
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    private func timeBounds(_ recording: Recording) -> ClosedRange<Double> {
        let start = recording.readings.first?.time ?? 0
        return start...(recording.readings.last?.time ?? start)
    }

    private func performWaveformAction(_ action: WaveformPointerAction, at time: Double,
                                       waveform: Waveform, recording: Recording) -> Bool {
        switch action {
        case .inspectTime:
            guard let index = WaveformNavigation.nearestSampleIndex(to: time, in: waveform.visible) else { return false }
            let sample = recording.readings[index]
            cursor = sample.time
            let relative = tr("记录位置 \(sample.time.formatted(selectionTimeFormat)) 秒")
            pointTime = recording.recordedWallClock(at: index).map { relative + "\n" + $0 } ?? relative
            return true
        case .scroll(let steps, let zoomAtPointer, let fixedAxis):
            if let fixedAxis, verticalAxis == .fixed {
                if let updated = WaveformNavigation.adjustFixedAxis(axisBounds, steps: steps, scaling: fixedAxis == .scale) {
                    fixedBounds[signal] = updated
                    axes[signal] = .fixed
                }
                return true
            }
            guard capture == nil || displayPaused else { return false }
            let bounds = pausedCapture?.historyBounds ?? timeBounds(recording)
            let target = requestedHistoryRange ?? waveform.bounds
            let scale = pow(0.9, steps)
            if zoomAtPointer {
                navigate(to: WaveformNavigation.zoom(target, within: bounds, around: time, scale: scale))
            } else if selection != nil {
                navigate(to: WaveformNavigation.viewport(target, within: bounds, scale: scale))
            } else {
                navigate(to: WaveformNavigation.viewport(target, within: bounds, shift: -0.1 * steps))
            }
            return true
        }
    }

    private func liveWindow(in bounds: ClosedRange<Double>) -> ClosedRange<Double> {
        max(bounds.lowerBound, bounds.upperBound - max(span, 0.001))...bounds.upperBound
    }

    private func navigate(to range: ClosedRange<Double>) {
        guard let paused = pausedCapture, let control = captureControl else { zoomRange = range; return }
        seekTask?.cancel()
        requestedHistoryRange = nil
        if contains(loadedHistoryRange, range) {
            zoomRange = range
        } else if let first = paused.readings.first?.time, let last = paused.readings.last?.time,
                  contains(first...last, range) {
            captureHistory = nil
            loadedHistoryRange = nil
            zoomRange = range
        } else {
            requestedHistoryRange = range
            seekTask = Task {
                do {
                    // Let dragging discard superseded ranges before opening any segment.
                    try await Task.sleep(for: .milliseconds(55))
                    let read = Task.detached(priority: .userInitiated) {
                        try control.readHistory(range, generation: paused.generation)
                    }
                    let slice = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
                    guard !Task.isCancelled, pausedCapture?.generation == paused.generation else { return }
                    captureHistory = slice
                    loadedHistoryRange = range
                    zoomRange = range
                    requestedHistoryRange = nil
                } catch is CancellationError {
                    if !Task.isCancelled { requestedHistoryRange = nil }
                } catch {
                    guard !Task.isCancelled else { return }
                    requestedHistoryRange = nil
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func contains(_ outer: ClosedRange<Double>?, _ inner: ClosedRange<Double>) -> Bool {
        guard let outer else { return false }
        return outer.contains(inner.lowerBound) && outer.contains(inner.upperBound)
    }

    private func showStatistics(_ source: Recording, range: ClosedRange<Double>) {
        statisticsTask?.cancel()
        if statisticsPanel == nil { statisticsPanel = SelectionStatisticsPanel() }
        guard let paused = pausedCapture, let control = captureControl else {
            presentStatistics(source, range: range)
            return
        }
        let backingRange = loadedHistoryRange ?? timeBounds(source)
        let pauseEnd = paused.historyBounds?.upperBound ?? range.upperBound
        var query = range
        if contains(backingRange, range) {
            if pauseEnd <= range.upperBound || source.readings.last?.time == pauseEnd
                || source.readings.readings(in: range.upperBound.nextUp...pauseEnd).count >= CaptureControl.statisticsLookahead {
                presentStatistics(source, range: range)
                return
            }
            // Keep the block grouping of the already-loaded history when supplying its trailing points.
            query = min(source.readings.first?.time ?? range.lowerBound, range.lowerBound)...range.upperBound
        }
        let historyRange = query
        statisticsTask = Task {
            let captured = Task.detached(priority: .userInitiated) {
                try control.readHistory(historyRange, generation: paused.generation, extendThrough: pauseEnd)
            }
            do {
                let selected = try await withTaskCancellationHandler { try await captured.value } onCancel: { captured.cancel() }
                guard !Task.isCancelled, pausedCapture?.generation == paused.generation else { return }
                presentStatistics(selected, range: range)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func presentStatistics(_ source: Recording, range: ClosedRange<Double>) {
        if statisticsPanel?.isVisible == true { statisticsPanel?.update(source, range: range) }
        else { statisticsPanel?.show(source, range: range) }
    }

    private func moveSelection(_ previous: ClosedRange<Double>, by delta: Double, within bounds: ClosedRange<Double>,
                               viewport: ClosedRange<Double>) {
        let next = selectionEndpoint.move(previous, by: delta, within: bounds)
        let endpoint = selectionEndpoint == .start ? next.lowerBound : next.upperBound
        selection = next
        if !viewport.contains(endpoint) {
            navigate(to: WaveformNavigation.viewport(viewport, within: bounds, center: endpoint))
        }
    }

    private func analysisToolbar(_ recording: Recording, waveform: Waveform) -> some View {
        let viewport = waveform.bounds
        return HStack(spacing: 10) {
            if capture != nil {
                Button(displayPaused ? tr("恢复跟随") : tr("暂停画面")) {
                    if displayPaused { resetInspection(); span = 1; position = 1 }
                    else { pausedCapture = latestCapture }
                }
            }

            Menu(tr("区间")) {
                Button(tr("输入起止时间…")) { openAnalysisDialog(.range, viewport: viewport) }
                Button(tr("放大选区")) { if let selection { navigate(to: selection) } }.disabled(selection == nil)
                Button(tr("取消选区")) { selection = nil }.disabled(selection == nil)
                if let bounds = pausedCapture?.historyBounds {
                    Button(tr("回到暂停位置")) { navigate(to: liveWindow(in: bounds)) }
                } else {
                    Button(tr("恢复全程")) {
                        span = 0
                        zoomRange = nil
                        position = 1
                    }
                }
            }
            .disabled(capture != nil && !displayPaused)
            Button(tr("区间统计…")) {
                showStatistics(recording, range: selection ?? viewport)
            }
                .disabled((capture != nil && !displayPaused) || requestedHistoryRange != nil)

            Spacer()
            Menu(tr("纵轴")) {
                Picker(tr("比例"), selection: Binding(get: { verticalAxis }, set: { axes[signal] = $0 })) {
                    ForEach(WaveformAxis.allCases.filter { $0 != .fixed }) { Text(localizedLabel($0.rawValue)).tag($0) }
                    if fixedBounds[signal] != nil || waveformPreferences.axis == .fixed {
                        Text(localizedLabel(WaveformAxis.fixed.rawValue)).tag(WaveformAxis.fixed)
                    }
                }
                Button(tr("设置固定范围…")) { openAnalysisDialog(.axis, viewport: viewport) }
                Button(tr("采用默认纵轴")) { axes.removeValue(forKey: signal); fixedBounds.removeValue(forKey: signal) }
                    .disabled(axes[signal] == nil && fixedBounds[signal] == nil)
            }
            Menu(tr("测量")) {
                Button(tr("跳到可见峰值")) {
                    cursor = waveform.peakTime
                }
                .disabled(waveform.peakTime == nil)
                Button(tr("跳到记录峰值")) {
                    let peaks = capture == nil ? recordingSummary?.peaks : pausedCapture?.peaks
                    guard let peak = peaks?[signal]?.time else { return }
                    cursor = peak
                    if !viewport.contains(peak) {
                        let bounds = pausedCapture?.historyBounds ?? timeBounds(recording)
                        navigate(to: WaveformNavigation.viewport(viewport, within: bounds, center: peak))
                    }
                }
                .disabled(capture == nil ? recordingSummary?.peaks[signal] == nil : !displayPaused)
                Toggle(tr("显示读数浮窗"), isOn: readoutPreferences.$showPanel)
                Button(tr("设置电流参考线…")) { openAnalysisDialog(.reference, viewport: viewport) }
                Button(tr("上一个交点")) { findCrossing(recording, viewport: viewport, forward: false) }
                    .disabled(reference == nil || signal != .current)
                Button(tr("下一个交点")) { findCrossing(recording, viewport: viewport, forward: true) }
                    .disabled(reference == nil || signal != .current)
                Button(tr("清除参考线和游标")) { reference = nil; cursor = nil }
                    .disabled(reference == nil && cursor == nil)
                Divider()
                Button(tr("清空记录…"), role: .destructive) { confirmClear = true }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func findCrossing(_ recording: Recording, viewport: ClosedRange<Double>, forward: Bool) {
        guard let reference else { return }
        let points = MeasurementAnalysis.crossings(in: recording.readings.readings(inMeasurementRange: selection ?? viewport),
                                                   at: reference, sampleInterval: recording.detail.interval)
        let found = forward
            ? points.first { $0 > (cursor ?? -.infinity) }
            : points.last { $0 < (cursor ?? .infinity) }
        if let found {
            cursor = found
            if !viewport.contains(found), let selection { navigate(to: selection) }
        } else {
            error = tr("当前范围内没有更多交点。")
        }
    }

    private func openAnalysisDialog(_ dialog: AnalysisDialog, viewport: ClosedRange<Double>? = nil) {
        let range = selection ?? viewport ?? recordingRange
        validationError = nil
        copiedChart = false
        switch dialog {
        case .range:
            firstInput = String(range.lowerBound)
            secondInput = String(range.upperBound)
        case .axis:
            firstInput = String(axisBounds.lowerBound)
            secondInput = String(axisBounds.upperBound)
        case .reference:
            firstInput = reference.map { String($0) } ?? "0"
        case .chartImage:
            firstInput = "1440"
            secondInput = "900"
        case .pdf:
            firstInput = "3.7"
            secondInput = "500"
            reportProduct = recording?.name ?? ""
            reportWaveforms = false
            reportUsesWindowsCalculation = false
        }
        analysisDialog = dialog
    }

    private func analysisSheet(_ dialog: AnalysisDialog) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(localizedLabel(dialog.rawValue)).font(.title3.weight(.semibold))
            if dialog == .chartImage || dialog == .pdf {
                let range = visualExportRange
                Text(tr("导出范围 \(range.lowerBound.formatted(selectionTimeFormat))–\(range.upperBound.formatted(selectionTimeFormat)) 秒"))
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            dialogFields(dialog).disabled(busy)
            if let validationError { Text(validationError).foregroundStyle(.red) }
            if dialog == .chartImage {
                if busy {
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.small)
                        Text(tr("正在生成波形图片…"))
                    }.font(.caption).foregroundStyle(.secondary)
                } else if copiedChart {
                    Text(tr("已复制")).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button(tr("取消"), role: .cancel) { analysisDialog = nil }
                if dialog == .chartImage {
                    Button(tr("复制图片")) { queueReportExport(.chartImage, copyChart: true) }
                }
                Button(dialog == .chartImage || dialog == .pdf ? tr("继续…") : tr("应用")) {
                    saveAnalysisDialog(dialog)
                }.keyboardShortcut(.defaultAction)
            }
            .disabled(busy)
        }
        .textFieldStyle(.roundedBorder)
        .padding(24)
        .frame(width: 370)
        .interactiveDismissDisabled(busy)
        .onChange(of: [firstInput, secondInput]) { _ in copiedChart = false }
    }

    @ViewBuilder
    private func dialogFields(_ dialog: AnalysisDialog) -> some View {
        switch dialog {
        case .range:
            labeledInput(tr("起点（秒）"), text: $firstInput)
            labeledInput(tr("终点（秒）"), text: $secondInput)
        case .axis:
            labeledInput(tr("下限（\(signal.unit)）"), text: $firstInput)
            labeledInput(tr("上限（\(signal.unit)）"), text: $secondInput)
        case .reference:
            labeledInput(tr("电流（mA）"), text: $firstInput)
        case .chartImage:
            labeledInput(tr("宽度（像素）"), text: $firstInput)
            labeledInput(tr("高度（像素）"), text: $secondInput)
        case .pdf:
            labeledInput(tr("产品名称"), text: $reportProduct)
            labeledInput(tr("电池电压（V）"), text: $firstInput)
            labeledInput(tr("电池容量（mAh）"), text: $secondInput)
            if let recording, recording.windowsBlocks?.first?.rawPointCount != 0 {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("统计口径")).font(.caption).foregroundStyle(.secondary)
                    Picker(tr("统计口径"), selection: $reportUsesWindowsCalculation) {
                        Text("Mac").tag(false)
                        Text("Windows 2.2.1.2").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()
                }
            }
            Toggle(tr("附加电流、电压和功率波形页"), isOn: $reportWaveforms)
        }
    }

    private func labeledInput(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(label, text: text).labelsHidden()
        }
    }

    private func saveAnalysisDialog(_ dialog: AnalysisDialog) {
        if dialog == .chartImage || dialog == .pdf {
            queueReportExport(dialog)
            return
        }
        let first = Double(firstInput.trimmingCharacters(in: .whitespaces))
        let second = Double(secondInput.trimmingCharacters(in: .whitespaces))
        guard let first, first.isFinite, abs(first) < 1e100 else {
            validationError = tr("请输入有效的数值。")
            return
        }
        if dialog == .reference {
            reference = first
            signal = .current
        } else {
            guard let second, second.isFinite, abs(second) < 1e100, second > first else {
                validationError = tr("上限必须大于下限。")
                return
            }
            if dialog == .range {
                let range = first...second
                guard let source = displayedRecording, contains(pausedCapture?.historyBounds ?? timeBounds(source), range) else {
                    validationError = tr("起止时间须在当前记录范围内。")
                    return
                }
                if displayPaused, second - first > Self.historyWindow {
                    validationError = tr("采集中每次最多回看 10 秒。")
                    return
                }
                selection = range
                if displayPaused { navigate(to: range) }
            } else {
                fixedBounds[signal] = first...second
                axes[signal] = .fixed
            }
        }
        analysisDialog = nil
    }

    private var recordingRange: ClosedRange<Double> {
        let first = recording?.readings.first?.time ?? 0
        return first...(recording?.readings.last?.time ?? first)
    }

    private var visualExportRange: ClosedRange<Double> {
        WaveformNavigation.exportRange(in: recordingRange, selection: selection, zoom: zoomRange,
                                       duration: span == 0 ? nil : span, position: position)
    }

    private func queueReportExport(_ dialog: AnalysisDialog, copyChart: Bool = false) {
        guard let recording, !busy else { return }
        let range = visualExportRange
        if dialog == .chartImage {
            queueChartPNG(recording, range: range, copy: copyChart)
            return
        }
        let product = reportProduct.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !product.isEmpty, let voltage = Double(firstInput), let capacity = Double(secondInput),
              voltage.isFinite, voltage > 0, capacity.isFinite, capacity > 0, (voltage * capacity).isFinite else {
            validationError = tr("请输入产品名称、正电池电压和正电池容量。")
            return
        }
        let includeWaveformPage = reportWaveforms
        let windowsCalculation = reportUsesWindowsCalculation
        let waveformStyles = Dictionary(uniqueKeysWithValues: Signal.allCases.map { ($0, waveformPreferences.style(for: $0)) })
        busy = true
        analysisDialog = nil
        Task { @MainActor in
            defer { busy = false }
            await Task.yield()
            guard let url = visualSaveDestination(.pdf, name: recording.name) else { return }
            do {
                try await ReportExport.writePDF(recording: recording, range: range, product: product,
                                                batteryVoltage: voltage, batteryCapacity: capacity,
                                                includeWaveformPage: includeWaveformPage, windowsCalculation: windowsCalculation,
                                                styles: waveformStyles, to: url)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func queueChartPNG(_ recording: Recording, range: ClosedRange<Double>, copy: Bool) {
        guard let width = Int(firstInput), let height = Int(secondInput),
              ReportExport.chartPNGDimensions.contains(width), ReportExport.chartPNGDimensions.contains(height) else {
            validationError = tr("宽度和高度均须为 1–17,000 像素。")
            return
        }
        let signal = signal
        let style = waveformPreferences.style(for: signal)
        copiedChart = false
        validationError = nil
        busy = true
        if !copy { analysisDialog = nil }
        Task { @MainActor in
            defer { busy = false }
            await Task.yield()
            let destination = copy ? nil : visualSaveDestination(.png, name: recording.name)
            guard copy || destination != nil else { return }
            do {
                let png = try await ReportExport.chartPNG(recording: recording, range: range, signal: signal,
                                                          width: width, height: height, style: style)
                if let destination {
                    try await Task.detached(priority: .userInitiated) {
                        try png.write(to: destination, options: .atomic)
                    }.value
                } else {
                    try ReportExport.copyChartPNG(png)
                    copiedChart = true
                }
            } catch {
                if copy { validationError = error.localizedDescription }
                else { self.error = error.localizedDescription }
            }
        }
    }

    private func exportWindow() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        do {
            let snapshot = try ReportExport.windowPNG(window)
            writeVisual(.png, name: recording?.name ?? "IOTPower") { url in
                try snapshot.write(to: url, options: .atomic)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func openCloudScreenshots() {
        var snapshot: CloudScreenshotSnapshot?
        if canCaptureCloudScreenshot, let window = NSApp.keyWindow ?? NSApp.mainWindow {
            do {
                let capturedAt = Date()
                snapshot = CloudScreenshotSnapshot(png: try ReportExport.windowPNG(window, capturedAt: capturedAt), capturedAt: capturedAt)
            } catch {
                self.error = error.localizedDescription
                return
            }
        }
        cloudScreenshots = CloudScreenshotRequest(connectionName: captureStatus?.cloudConnectionName ?? "",
                                                  snapshot: snapshot, control: captureControl)
    }

    private func visualSaveDestination(_ type: UTType, name: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name + "." + (type.preferredFilenameExtension ?? "")
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func writeVisual(_ type: UTType, name: String, _ write: (URL) throws -> Void) {
        guard let url = visualSaveDestination(type, name: name) else { return }
        do { try write(url) } catch { self.error = error.localizedDescription }
    }

    private func resetInspection() {
        seekTask?.cancel()
        statisticsTask?.cancel()
        captureHistory = nil
        requestedHistoryRange = nil
        loadedHistoryRange = nil
        selection = nil
        zoomRange = nil
        cursor = nil
        pausedCapture = nil
        statisticsPanel?.close()
    }

    private func clearRecording() {
        captureControl?.clear()
        recording = nil
        recordingSummary = nil
        completedTotals = nil
        latestCapture = nil
        droppedFrames = 0
        if capture == nil { captureStatus = nil }
        resetInspection()
        span = capture == nil ? 0 : 1
        position = 1
    }

    private func showDemo() {
        let example = Recording.example()
        recording = example
        recordingSummary = RecordingSummary(example)
        completedTotals = nil
        captureStatus = nil
        droppedFrames = 0
        resetInspection()
    }

    private var cumulativeReadout: some View {
        let totals = capture == nil ? (completedTotals ?? recordingSummary?.totals) : latestCapture?.totals
        let value = totalQuantity == .energy ? totals?.energy : totals?.charge
        let display = DisplayQuantity(value, unit: "m" + totalQuantity.baseUnit, automatic: true)
        return HStack(spacing: 9) {
            Text(capture != nil || completedTotals != nil ? tr("本次采集累计") : tr("记录累计"))
                .foregroundStyle(.secondary)
            Picker(tr("累计量"), selection: $totalQuantity) {
                ForEach(TotalQuantity.allCases) { Text(localizedLabel($0.rawValue)).tag($0) }
            }.labelsHidden().fixedSize()
            Text("\(number(display.value)) \(display.unit)").monospacedDigit()
            Spacer()
        }
        .help(tr("按原版的块均值和块时间戳累计，包含相邻块之间的缺帧时间。"))
        .font(.subheadline)
        .padding(.horizontal, 4)
    }

    private var panel: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(.primary.opacity(0.1), lineWidth: 1)
            }
    }

    private func metric(_ title: String, _ value: Double?, _ unit: String, color: Color? = nil,
                        emphasized: Bool = false) -> some View {
        let display = DisplayQuantity(value, unit: unit, automatic: automaticUnits)
        return VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(number(display.value))
                    .font(.system(size: 25, weight: emphasized ? .semibold : .medium, design: .monospaced))
                    .foregroundStyle(color ?? .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                Text(display.unit).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func number(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value.formatted(.number.precision(.fractionLength(3)))
    }

    private func chooseRecording() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Recording.filenameExtensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(url)
    }

    private func load(_ url: URL) {
        loadRecording { try Recording.load(url) }
    }

    private func loadRecording(_ read: @escaping @Sendable () throws -> Recording) {
        guard !busy, capture == nil else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let (loaded, summary) = try await Task.detached(priority: .userInitiated) {
                    let loaded = try read()
                    return (loaded, RecordingSummary(loaded))
                }.value
                recording = loaded
                recordingSummary = summary
                completedTotals = nil
                span = 0
                position = 1
                resetInspection()
                captureStatus = nil
                droppedFrames = 0
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func exportRecording(_ format: RecordingFormat) {
        guard let recording, capture == nil else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.type]
        panel.nameFieldStringValue = recording.name + "." + format.fileExtension
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) { try format.write(recording, to: url) }.value
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func exportWindowsExecutable() {
        guard let recording, let executable = UTType(filenameExtension: "exe") else { return }
        let input = NSOpenPanel()
        input.title = tr("选择原版 Windows IOTPower.exe")
        input.allowedContentTypes = [executable]
        guard input.runModal() == .OK, let template = input.url else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [executable]
        panel.nameFieldStringValue = recording.name + ".exe"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try recording.writeWindowsExecutable(template: template, to: url)
                }.value
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private var historyPicker: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let session = selectedHistory {
                historyDetail(session)
            } else if history.isEmpty {
                Text(tr("历史记录")).font(.title3.weight(.semibold))
                Text(tr("还没有自动保存的采样记录。")).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                Text(tr("历史记录")).font(.title3.weight(.semibold))
                List(history) { session in
                    Button {
                        if let bounds = session.segments.first?.metadata?.bounds {
                            historyStart = String(bounds.lowerBound)
                            historyEnd = String(bounds.upperBound)
                            historyRangeError = nil
                            selectedHistory = session
                        } else if let entry = session.segments.first {
                            showHistory = false
                            load(entry.url)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(session.name).lineLimit(1)
                                Text(tr("\(session.segments.count) 段 · \(session.modified.formatted(date: .abbreviated, time: .shortened))"))
                                    .font(.caption).foregroundStyle(.secondary)
                                if let detail = session.detail { Text(detail.label).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            if session.interrupted {
                                Text(tr("可恢复")).font(.caption.weight(.medium)).foregroundStyle(.orange)
                            }
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .frame(minHeight: 200, idealHeight: 300, maxHeight: 360)
            }
            HStack {
                Button(tr("在 Finder 中显示")) {
                    do {
                        let directory = try CaptureJournal.historyDirectory()
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([directory])
                    } catch {
                        showHistory = false
                        self.error = error.localizedDescription
                    }
                }
                Spacer()
                Button(tr("完成")) { showHistory = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 560)
    }

    private func historyDetail(_ session: CaptureHistorySession) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(tr("返回历史记录"), systemImage: "chevron.left") { selectedHistory = nil }
            Text(session.name).font(.title3.weight(.semibold)).lineLimit(1)
            if let instrument = session.instrument {
                Text(instrument.label).font(.callout).foregroundStyle(.secondary)
            }
            List(Array(session.segments.enumerated()), id: \.element.id) { item in
                let entry = item.element
                HStack {
                    Text(tr("第 \(item.offset + 1) 段"))
                    if let bounds = entry.metadata?.bounds {
                        Text(historyTimeLabel(bounds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if entry.metadata != nil && entry.metadata?.bounds == nil {
                        Text(tr("记录中没有采样数据。")).font(.caption).foregroundStyle(.secondary)
                    } else {
                        if entry.interrupted { Text(tr("可恢复")).font(.caption).foregroundStyle(.orange) }
                        Button(tr("打开整段")) {
                            showHistory = false
                            load(entry.url)
                        }
                    }
                }
            }
            .frame(minHeight: 160, idealHeight: 220, maxHeight: 280)
            if let bounds = session.bounds {
                Text(tr("按采集时间打开区间（\(historyTimeLabel(bounds))）"))
                    .font(.subheadline.weight(.medium))
                HStack {
                    TextField(tr("起点（秒）"), text: $historyStart).textFieldStyle(.roundedBorder)
                    TextField(tr("终点（秒）"), text: $historyEnd).textFieldStyle(.roundedBorder)
                    Button(tr("打开区间")) { openHistoryRange(session, bounds: bounds) }.buttonStyle(.borderedProminent)
                }
                if let historyRangeError {
                    Text(historyRangeError).font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    private func historyTimeLabel(_ bounds: ClosedRange<Double>) -> String {
        let format = FloatingPointFormatStyle<Double>.number.grouping(.never).precision(.fractionLength(0...4))
        return tr("\(bounds.lowerBound.formatted(format)) – \(bounds.upperBound.formatted(format)) 秒")
    }

    private func openHistoryRange(_ session: CaptureHistorySession, bounds: ClosedRange<Double>) {
        guard let start = Double(historyStart.trimmingCharacters(in: .whitespacesAndNewlines)),
              let end = Double(historyEnd.trimmingCharacters(in: .whitespacesAndNewlines)),
              bounds.contains(start), bounds.contains(end), start <= end else {
            historyRangeError = tr("请输入从小到大排列且在采集时段内的起止秒数。")
            return
        }
        showHistory = false
        loadRecording { try session.read(start...end) }
    }

    private func browseHistory() {
        busy = true
        Task {
            defer { busy = false }
            do {
                history = try await Task.detached(priority: .userInitiated) { try CaptureJournal.history() }.value
                selectedHistory = nil
                showHistory = true
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private var devicePicker: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("连接 IoT Power")).font(.title3.weight(.semibold))
            if scanning {
                ProgressView(tr("正在搜索 USB 设备…")).frame(height: 44)
            } else if devices.isEmpty {
                Text(tr("未发现 IoT Power CC、Pro 或 Plus。请用数据线连接设备的 PC 口，再刷新。"))
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44, alignment: .leading)
            } else {
                Picker(tr("USB 设备"), selection: $selectedDevice) {
                    ForEach(devices) { device in
                        Text(device.title).tag(Optional(device))
                    }
                }
            }
            connectionCapabilities(.usb)
            CaptureStorageSettings()
            HStack {
                Button(tr("刷新"), action: scanDevices).disabled(scanning)
                Spacer()
                Button(tr("取消"), role: .cancel) { showDevices = false }
                Button(tr("开始采集")) {
                    guard let selectedDevice else { return }
                    showDevices = false
                    let identity = CaptureIdentity(transport: .usb, model: selectedDevice.model)
                    startCapture(name: selectedDevice.productName, identity: identity,
                                 cloudConnectionName: selectedDevice.serialNumber) { options, control, onReady, onUpdate in
                        await selectedDevice.capture(options: options, control: control, onReady: onReady, onUpdate: onUpdate)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedDevice == nil || scanning)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private func chooseDevice() {
        showDevices = true
        scanDevices()
    }

    private func scanDevices() {
        scanning = true
        Task {
            defer { scanning = false }
            do {
                devices = try await Task.detached(priority: .userInitiated) {
                    try USBDevice.available()
                }.value
                selectedDevice = devices.first
            } catch {
                showDevices = false
                self.error = error.localizedDescription
            }
        }
    }

    private var serialPicker: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("连接 IoT Power V1")).font(.title3.weight(.semibold))
            if serialPorts.isEmpty {
                Text(tr("没有发现 USB 串口。连接仪表后刷新列表。")).foregroundStyle(.secondary)
                    .frame(minHeight: 44, alignment: .leading)
            } else {
                Picker(tr("串口"), selection: $selectedSerialPort) {
                    ForEach(serialPorts) { port in Text(port.title).tag(Optional(port)) }
                }
            }
            connectionCapabilities(.serial)
            CaptureStorageSettings()
            HStack {
                Button(tr("刷新"), action: scanSerialPorts)
                Spacer()
                Button(tr("取消"), role: .cancel) { showSerial = false }
                Button(tr("开始采集")) {
                    guard let port = selectedSerialPort else { return }
                    showSerial = false
                    let identity = CaptureIdentity(transport: .serial, model: .v1)
                    startCapture(name: "IoT Power V1", identity: identity) { options, control, onReady, onUpdate in
                        await port.capture(options: options, control: control, onReady: onReady, onUpdate: onUpdate)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedSerialPort == nil)
            }
        }
        .padding(24)
        .frame(width: 440)
    }

    private func chooseSerial() {
        showSerial = true
        scanSerialPorts()
    }

    private func scanSerialPorts() {
        do {
            serialPorts = try SerialPort.available()
            selectedSerialPort = serialPorts.first
        } catch {
            showSerial = false
            self.error = error.localizedDescription
        }
    }

    private var tcpPicker: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("连接 TCP 设备")).font(.title3.weight(.semibold))
            TextField(tr("主机或地址"), text: $tcpAddress)
                .textFieldStyle(.roundedBorder)
            Text(tr("例如 192.168.1.50:23365。只输入端口时连接本机。"))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let tcpInputError { Text(tcpInputError).foregroundStyle(.red) }
            connectionCapabilities(.tcp)
            CaptureStorageSettings()
            HStack {
                Spacer()
                Button(tr("取消"), role: .cancel) { showTCP = false }
                Button(tr("开始采集")) {
                    do {
                        let endpoint = try TCPEndpoint(tcpAddress)
                        lastTCPAddress = tcpAddress
                        showTCP = false
                        let identity = CaptureIdentity(transport: .tcp, model: nil)
                        startCapture(name: endpoint.title, identity: identity, cloudConnectionName: tcpAddress) { options, control, onReady, onUpdate in
                            await endpoint.capture(options: options, control: control, onReady: onReady, onUpdate: onUpdate)
                        }
                    } catch {
                        tcpInputError = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
    }

    private func chooseTCP() {
        tcpAddress = lastTCPAddress
        tcpInputError = nil
        showTCP = true
    }

    private func connectionCapabilities(_ transport: CaptureTransport) -> some View {
        Text(transport.capabilities).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func applyCaptureStopRule(_ rule: CaptureStopRule) {
        guard let control = captureControl, let capture, captureStatus?.phase != .stopping else { return }
        captureStopTimer?.cancel()
        captureStopRule = rule
        control.apply(rule)
        captureStopTimer = rule.seconds.map { seconds in
            Task { @MainActor in
                guard await control.waitForTimer(seconds: seconds), !Task.isCancelled, captureControl === control else { return }
                captureStatus?.phase = .stopping
                if captureStatus?.identity.model?.supportsAutomaticOutputShutdown == true {
                    captureStatus?.closingOutput = true
                } else {
                    capture.cancel()
                }
            }
        }
    }

    private func refreshInstrumentStatus() {
        guard let control = captureControl else { return }
        instrumentStatusTask?.cancel()
        let previous = control.outputStatusReply
        instrumentStatus = previous.value
        instrumentStatusLoading = true
        instrumentStatusTimedOut = false
        instrumentStatusMessage = nil
        control.requestOutputStatus()
        instrumentStatusTask = Task {
            for _ in 0..<20 {
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
                guard !Task.isCancelled, captureControl === control else { return }
                let reply = control.outputStatusReply
                if reply.revision != previous.revision {
                    instrumentStatus = reply.value
                    instrumentStatusLoading = false
                    return
                }
            }
            instrumentStatusLoading = false
            instrumentStatusTimedOut = true
        }
    }

    private func applyInstrumentOutput(_ draft: InstrumentOutputDraft) {
        guard !instrumentStatusLoading, !instrumentStatusWriting,
              let control = captureControl, let model = captureStatus?.identity.model,
              let id = control.beginOutputChange(model: model, draft: draft) else { return }
        instrumentStatusTask?.cancel()
        instrumentOutputChange = id
        instrumentStatusWriting = true
        instrumentStatusMessage = nil
        instrumentStatusTask = Task {
            for _ in 0..<55 {
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
                guard !Task.isCancelled, captureControl === control else { return }
                if let result = control.outputChangeResult(id) {
                    showOutputResult(result, control: control)
                    return
                }
            }
            control.failOutputChange(id, error: .timeout)
            showOutputResult(control.outputChangeResult(id) ?? .failure(.timeout), control: control)
        }
    }

    private func showOutputResult(_ result: Result<InstrumentOutputStatus, OutputCommandError>, control: CaptureControl) {
        instrumentOutputChange = nil
        instrumentStatusWriting = false
        instrumentStatus = control.outputStatusReply.value
        switch result {
        case .success:
            instrumentStatusMessage = tr("已应用，仪表已确认输出状态。")
        case .failure(let error):
            instrumentStatusMessage = error.localizedDescription
        }
    }

    private func startCapture(
        name: String, identity: CaptureIdentity, cloudConnectionName: String? = nil,
        using collect: @escaping (CaptureOptions, CaptureControl, @MainActor () -> Void,
                                  @MainActor (CaptureUpdate) -> Void) async -> CaptureResult
    ) {
        captureStatus = ConnectionStatus(name: name, identity: identity, cloudConnectionName: cloudConnectionName)
        diagnostics.append(CaptureDiagnosticEntry(phase: .connecting, identity: identity))
        latestCapture = nil
        droppedFrames = 0
        resetInspection()
        span = 1
        position = 1
        let options = CaptureOptions(segmentDuration: Double(CaptureOptions.configuredSegmentSeconds(segmentSeconds)),
                                     cache: captureCache,
                                     simplify: simplifyCapture, memoryAutoSave: memoryAutoSave,
                                     readFirmwareVersion: readFirmwareVersion)
        let control = CaptureControl()
        captureControl = control
        activeDetail = options.detail
        capture = Task.detached(priority: .userInitiated) {
            let result = await collect(options, control, {
                guard captureStatus?.phase == .connecting else { return }
                captureStatus?.phase = .waitingForSamples
                diagnostics.append(CaptureDiagnosticEntry(phase: .ready, identity: identity))
            }) { update in
                guard update.generation == control.generation else { return }
                if captureStatus?.receivedSamples == false {
                    diagnostics.append(CaptureDiagnosticEntry(phase: .receiving, identity: identity, version: update.firmwareVersion,
                                                              samples: update.count, dropped: update.droppedFrames))
                    captureStatus?.receivedSamples = true
                } else if let version = update.firmwareVersion, version != captureStatus?.firmwareVersion {
                    diagnostics.append(CaptureDiagnosticEntry(phase: .identified, identity: identity, version: version))
                }
                if captureStatus?.firmwareVersion != update.firmwareVersion {
                    captureStatus?.firmwareVersion = update.firmwareVersion
                }
                latestCapture = update
                droppedFrames = update.droppedFrames
                if captureStatus?.phase == .waitingForSamples || captureStatus?.phase == .connecting {
                    captureStatus?.phase = .receiving
                }
                if update.stoppingAutomatically {
                    captureStatus?.phase = .stopping
                    captureStatus?.closingOutput = identity.model?.supportsAutomaticOutputShutdown == true
                    showCaptureStopRule = false
                }
            }
            let summary = result.recording.map(RecordingSummary.init)
            await MainActor.run {
                let reason = result.stopReason
                let ending = CaptureConnectionPhase.ending(userStopped: captureStatus?.phase == .stopping,
                                                            hasError: result.issue != nil, automatic: reason != nil)
                let phase: CaptureDiagnosticEntry.Phase
                switch ending {
                case .failed: phase = .failed
                case .stopped: phase = .stopped
                case .automaticStop: phase = .automaticStop
                default: phase = .finished
                }
                diagnostics.append(CaptureDiagnosticEntry(phase: phase, identity: identity, version: result.firmwareVersion,
                                                          samples: result.sampleCount, dropped: result.droppedFrames,
                                                          errorCode: result.errorCode, stopReason: reason,
                                                          outputShutdown: result.outputShutdown))
                let completed = result.generation == control.generation ? result.recording : nil
                if let completed {
                    recording = completed
                    recordingSummary = summary
                    completedTotals = result.totals
                    droppedFrames = result.droppedFrames
                }
                captureStatus?.phase = ending
                captureStatus?.outputShutdown = result.outputShutdown
                let previousRecord = completed == nil && recording != nil ? tr(" · 仍显示上次记录") : ""
                let stopDetails = reason.map { tr(" · ") + $0.description } ?? ""
                captureStatus?.resultCounts = tr("本次采集 \(result.sampleCount.formatted()) 点 · 丢帧 \(result.droppedFrames.formatted())\(previousRecord)\(stopDetails)")
                latestCapture = nil
                capture = nil
                captureControl = nil
                captureStopTimer?.cancel()
                captureStopTimer = nil
                captureStopRule = CaptureStopRule()
                showCaptureStopRule = false
                instrumentStatusTask?.cancel()
                instrumentStatusTask = nil
                let interrupted: String?
                if reason == nil, let id = instrumentOutputChange, case .failure(let error)? = control.outputChangeResult(id) {
                    interrupted = error.localizedDescription
                } else {
                    interrupted = nil
                }
                instrumentOutputChange = nil
                instrumentStatusWriting = false
                showInstrumentStatus = false
                resetInspection()
                span = 0
                error = result.outputShutdown?.warning ?? result.issue ?? interrupted
            }
        }
    }
}
