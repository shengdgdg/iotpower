import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FirmwareMaintenanceView: View {
    private enum Page: String, CaseIterable {
        case check = "固件预检"
        case startup = "开机画面"
    }

    private enum UpgradeTarget {
        case usb(USBDevice)
        case v1(SerialPort)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var page = Page.check
    @State private var model: OutputModel
    private let instrument: Recording.Instrument?
    @State private var file: URL?
    @State private var expectedDigest = ""
    @State private var inspection: FirmwareInspection?
    @State private var imageFormat: StartupImageFormat
    @State private var artwork: StartupImage?
    @State private var preview: CGImage?
    @State private var artworkName: String?
    @State private var background = Color.black
    @State private var busy = false
    @State private var error: String?
    @State private var savedName: String?
    @State private var usbTargets: [USBDevice] = []
    @State private var usbTarget: USBDevice?
    @State private var serialTargets: [SerialPort] = []
    @State private var serialTarget: SerialPort?
    @State private var v1Recovery = false
    @State private var confirmUpgrade = false
    @State private var upgradeCancellation: FirmwareCancellation?
    @State private var upgradeProgress: FirmwareProgress?
    @State private var upgradeResult: String?

    init(instrument: Recording.Instrument? = nil) {
        self.instrument = instrument
        _model = State(initialValue: instrument?.model ?? .cc)
        _imageFormat = State(initialValue: instrument?.model == .pro ? .pro : .cc)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker(tr("设备维护"), selection: $page) {
                ForEach(Page.allCases, id: \.self) { Text(localizedLabel($0.rawValue)).tag($0) }
            }.pickerStyle(.segmented).disabled(busy)
            Group {
                switch page {
                case .check: firmware
                case .startup: startup
                }
            }.disabled(busy)
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            if let upgradeResult { Text(upgradeResult).font(.callout).textSelection(.enabled) }
            if let savedName { Label(tr("已存储 \(savedName)"), systemImage: "checkmark.circle").foregroundStyle(.secondary) }
            if let upgradeProgress {
                if case .writing(let written, let total) = upgradeProgress {
                    ProgressView(upgradeProgress.label, value: Double(written), total: Double(total))
                } else {
                    ProgressView(upgradeProgress.label)
                }
            }
            HStack {
                if busy && upgradeProgress == nil { ProgressView().controlSize(.small) }
                Spacer()
                if let upgradeCancellation, upgradeCancellation.canCancel {
                    Button(tr("取消升级")) {
                        upgradeCancellation.cancel()
                    }
                }
                Button(tr("完成")) { dismiss() }.disabled(busy).keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 650)
        .interactiveDismissDisabled(busy)
        .onChange(of: page) { _ in error = nil; savedName = nil }
        .onChange(of: model) { _ in
            inspection = nil; error = nil; usbTargets = []; usbTarget = nil; upgradeResult = nil
            serialTargets = []; serialTarget = nil; v1Recovery = false
        }
        .onChange(of: expectedDigest) { _ in inspection = nil; error = nil }
        .onChange(of: imageFormat) { _ in
            artwork = nil; preview = nil; artworkName = nil; error = nil; savedName = nil
        }
        .confirmationDialog(tr("向所选仪表写入固件？"), isPresented: $confirmUpgrade) {
            Button(tr("写入固件"), role: .destructive, action: upgrade)
            Button(tr("取消"), role: .cancel) { }
        } message: {
            Text(tr("写入期间请保持仪表连接和供电。开始擦除或传输后需等待完成。"))
        }
    }

    private var firmware: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(tr("目标型号"), selection: $model) {
                ForEach(OutputModel.allCases, id: \.self) { Text(localizedLabel($0.rawValue)).tag($0) }
            }
            Text(model.firmwareTransport).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            versionComparison
            TextField(tr("来源提供的 SHA-256（可留空）"), text: $expectedDigest)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
            HStack {
                Button(tr("选择固件…"), action: chooseFirmware)
                Text(file?.lastPathComponent ?? tr("未选择文件")).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                if let file { Button(tr("检查")) { verify(file) }.buttonStyle(.borderedProminent) }
            }
            if let inspection {
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                    fact(tr("格式"), inspection.format)
                    fact(tr("识别型号"), inspection.model?.rawValue ?? tr("待核实"))
                    fact(tr("版本"), inspection.version ?? tr("待核实"))
                    fact(tr("大小"), tr("\(inspection.fileSize.formatted()) 字节 · 固件数据 \(inspection.payloadBytes.formatted()) 字节"))
                    if let addresses = inspection.addressRange {
                        fact(tr("地址范围"), String(format: "0x%X–0x%X", addresses.lowerBound, addresses.upperBound))
                    }
                }
                Text(inspection.verification).font(.callout)
                if FirmwareVersionStatus.compare(inspection.version, to: model.embeddedFirmwareVersion) == .older {
                    Text(tr("此文件的固件版本低于上方参考版本。")).font(.callout).foregroundStyle(.orange)
                }
                if inspection.suppliedDigestMatches { Text(tr("与输入的 SHA-256 一致")).font(.caption).foregroundStyle(.secondary) }
                Text(inspection.sha256)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityLabel("SHA-256")
                    .accessibilityValue(inspection.sha256)
                upgradeControls(inspection)
            }
        }
    }

    private var selectedTarget: UpgradeTarget? {
        model == .v1 ? serialTarget.map(UpgradeTarget.v1) : usbTarget.map(UpgradeTarget.usb)
    }

    private func upgradeControls(_ inspection: FirmwareInspection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                if model == .v1 {
                    Picker(tr("升级目标 V1 串口"), selection: $serialTarget) {
                        Text(tr("选择 V1 串口")).tag(SerialPort?.none)
                        ForEach(serialTargets) { device in Text(device.title).tag(Optional(device)) }
                    }
                } else {
                    Picker(tr("升级目标 USB 仪表"), selection: $usbTarget) {
                        Text(tr("选择 USB 仪表")).tag(USBDevice?.none)
                        ForEach(usbTargets) { device in Text(device.title).tag(Optional(device)) }
                    }
                }
                Button(tr("刷新"), action: refreshUpgradeTargets)
                Button(tr("升级固件…")) { confirmUpgrade = true }
                    .disabled(selectedTarget == nil || (inspection.model != model && !inspection.suppliedDigestMatches))
            }
            if model == .v1 {
                Toggle(tr("V1 恢复模式（允许正常模式无应答）"), isOn: $v1Recovery)
            }
            if inspection.model != model && !inspection.suppliedDigestMatches {
                Text(FirmwareUpgradeError.unverifiedImage.localizedDescription).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func refreshUpgradeTargets() {
        let target = model
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                if target == .v1 {
                    serialTargets = try await Task.detached(priority: .userInitiated) { try SerialPort.verifiedAvailable() }.value
                    serialTarget = serialTargets.count == 1 ? serialTargets.first : nil
                    if serialTargets.isEmpty { error = tr("未发现 V1 所用的 CP210x 串口。") }
                } else {
                    let devices = try await Task.detached(priority: .userInitiated) { try USBDFUTransport().devices(for: target) }.value
                    usbTargets = devices.filter { !$0.portPath.isEmpty }
                    usbTarget = usbTargets.count == 1 ? usbTargets.first : nil
                    if usbTargets.isEmpty {
                        error = devices.isEmpty ? tr("未发现此型号的 USB 仪表。") : USBFirmwareUpgradeError.ambiguous.localizedDescription
                    }
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func upgrade() {
        guard let file, let inspection, let selectedTarget else { return }
        let target = model
        let expectedDigest = expectedDigest
        let recovery = v1Recovery
        let cancellation = FirmwareCancellation()
        upgradeCancellation = cancellation
        upgradeProgress = .preparing
        upgradeResult = nil
        error = nil
        busy = true
        FirmwareUpgradeActivity.isRunning = true
        Task {
            defer {
                busy = false
                upgradeProgress = nil
                upgradeCancellation = nil
                usbTargets = []
                self.usbTarget = nil
                serialTargets = []
                serialTarget = nil
                FirmwareUpgradeActivity.isRunning = false
            }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let progress: (FirmwareProgress) async -> Void = { update in
                        await MainActor.run { upgradeProgress = update }
                    }
                    switch selectedTarget {
                    case .usb(let device):
                        let image = try FirmwareInspection.prepareUSBUpgrade(file, target: target, expectedDigest: expectedDigest,
                                                                              inspectedDigest: inspection.sha256)
                        return try await USBFirmwareUpgrade.run(image, on: device, transport: USBDFUTransport(),
                                                               cancellation: cancellation, progress: progress)
                    case .v1(let device):
                        let image = try FirmwareInspection.prepareV1Upgrade(file, expectedDigest: expectedDigest,
                                                                             inspectedDigest: inspection.sha256)
                        try cancellation.check()
                        let link = try V1FirmwareSerialLink(port: device)
                        return try await V1FirmwareUpgrade.run(image, over: link, recovery: recovery,
                                                              cancellation: cancellation, progress: progress)
                    }
                }.value
                upgradeResult = result.label
            } catch is CancellationError {
                upgradeResult = tr("已在擦除或写入前取消升级。")
            } catch { self.error = error.localizedDescription }
        }
    }

    private var versionComparison: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
            fact(tr("原版参考固件"), model.embeddedFirmwareVersion.map { tr("\($0) · Windows 2.2.1.2 内嵌包") } ?? tr("此型号暂无已核对的参考包"))
            if let instrument, instrument.model == model {
                fact(tr("仪表版本"), instrument.firmwareVersion ?? tr("未读到"))
                let status = FirmwareVersionStatus.compare(instrument.firmwareVersion, to: model.embeddedFirmwareVersion)
                if status != .unread && status != .noReference {
                    fact(tr("版本比对"), status.label)
                }
            }
        }
    }

    private var startup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(tr("目标型号"), selection: $imageFormat) {
                ForEach(StartupImageFormat.allCases) { Text(localizedLabel($0.rawValue)).tag($0) }
            }
            Text(imageFormat.description).font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 22) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(background)
                    if let preview {
                        Image(preview, scale: 1, label: Text(tr("开机画面预览")))
                            .resizable().interpolation(.none).scaledToFit().padding(10)
                    }
                }.frame(width: 290, height: 250)
                VStack(alignment: .leading, spacing: 12) {
                    Button(tr("导入 LVGL 图片…"), action: chooseArtwork)
                    if let artworkName { Text(artworkName).font(.caption).lineLimit(2) }
                    ColorPicker(tr("背景色"), selection: $background, supportsOpacity: false)
                    Button(tr("生成定制包…")) { saveStartupPackage(useArtwork: true) }.disabled(artwork == nil)
                    Button(tr("生成默认画面恢复包…")) { saveStartupPackage(useArtwork: false) }
                }
            }
            Text(tr("生成的 BIN 使用所选型号的 Windows 原版固件作为底包。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }.font(.callout)
    }

    private func chooseFirmware() {
        guard let url = chooseFile(tr("选择固件"), extensions: ["iotupd", "zip", "bin", "dfu", "hex", "srec", "s19", "mot"]) else { return }
        file = url
        verify(url)
    }

    private func verify(_ url: URL) {
        let target = model
        let digest = expectedDigest
        inspection = nil
        busy = true
        error = nil
        upgradeResult = nil
        Task {
            defer { busy = false }
            do {
                inspection = try await Task.detached(priority: .userInitiated) {
                    try FirmwareInspection.inspect(url, target: target, expectedDigest: digest)
                }.value
            } catch { self.error = error.localizedDescription }
        }
    }

    private func chooseArtwork() {
        guard let url = chooseFile(tr("选择开机图片"), extensions: ["bin"]) else { return }
        error = nil
        savedName = nil
        do {
            let image = try StartupImage(FirmwareInspection.read(url, limit: imageFormat.byteCount), format: imageFormat)
            preview = try image.preview()
            artwork = image
            artworkName = url.lastPathComponent
        } catch { self.error = error.localizedDescription }
    }

    private func saveStartupPackage(useArtwork: Bool) {
        guard !useArtwork || artwork != nil else { return }
        guard let url = chooseFile(tr("选择 Windows 原版内嵌固件 BIN"), extensions: ["bin"]) else { return }
        guard let color = NSColor(background).usingColorSpace(.sRGB) else { return }
        func channel(_ value: CGFloat) -> UInt8 { UInt8((min(1, max(0, value)) * 255).rounded()) }
        let components = (channel(color.redComponent), channel(color.greenComponent), channel(color.blueComponent))
        let format = imageFormat
        let image = useArtwork ? artwork : nil
        error = nil
        savedName = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let package = try await Task.detached(priority: .userInitiated) {
                    let base = try FirmwareInspection.read(url, limit: format.slot)
                    return try StartupImage.package(firmware: base, format: format, image: image, background: components)
                }.value
                let panel = NSSavePanel()
                panel.allowedContentTypes = [UTType(filenameExtension: "bin") ?? .data]
                panel.nameFieldStringValue = "IOTPower-\(format.rawValue)-\(useArtwork ? "startup" : "default").bin"
                guard panel.runModal() == .OK, let output = panel.url else { return }
                guard output.resolvingSymlinksInPath() != url.resolvingSymlinksInPath() else {
                    throw FirmwareInspectionError.wouldOverwriteStartupBase
                }
                try package.write(to: output, options: .atomic)
                savedName = output.lastPathComponent
            } catch { self.error = error.localizedDescription }
        }
    }

    private func chooseFile(_ title: String, extensions: [String]) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        return panel.runModal() == .OK ? panel.url : nil
    }
}
