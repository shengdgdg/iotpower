import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum CaptureTransport: String, Equatable {
    case usb = "USB"
    case serial = "V1 串口"
    case tcp = "TCP"

    var capabilities: String {
        switch self {
        case .usb: return tr("CC、Pro、Plus 实时采样，可查询固件并在仪表状态中设置输出。CC 需要在仪表端启用 PPS。")
        case .serial: return tr("V1 实时采样，可查询固件并在仪表状态中设置输出。")
        case .tcp: return tr("从网络接收采样。这个入口只提供读数、回看和记录。")
        }
    }
}

struct CaptureIdentity: Equatable {
    let transport: CaptureTransport
    let model: OutputModel?
}

enum CaptureConnectionPhase: String {
    case connecting = "正在连接"
    case waitingForSamples = "已连接，等待采样"
    case receiving = "正在采集"
    case stopping = "正在停止"
    case stopped = "已停止采集"
    case automaticStop = "已自动停止"
    case ended = "来源已结束"
    case failed = "采集失败"

    static func ending(userStopped: Bool, hasError: Bool, automatic: Bool = false) -> Self {
        if hasError { return .failed }
        if automatic { return .automaticStop }
        return userStopped ? .stopped : .ended
    }
}

struct CaptureDiagnosticEntry: Equatable {
    enum Phase: String {
        case connecting = "开始连接"
        case ready = "已连接，等待采样"
        case receiving = "收到采样"
        case identified = "读到固件版本"
        case finished = "采集结束"
        case stopped = "手动停止"
        case automaticStop = "自动停止"
        case failed = "采集错误"
    }

    let phase: Phase
    let identity: CaptureIdentity
    var version: String? = nil
    var samples: Int? = nil
    var dropped: UInt64? = nil
    var errorCode: String? = nil
    var stopReason: CaptureStopReason? = nil
    var outputShutdown: InstrumentOutputShutdown? = nil
    var time = Date()
}

@MainActor
final class CaptureDiagnostics: ObservableObject {
    @Published private(set) var entries: [CaptureDiagnosticEntry] = []

    func append(_ entry: CaptureDiagnosticEntry) {
        entries.append(entry)
        let expired = entries.count - 50
        if expired > 0 { entries.removeFirst(expired) }
    }

    func report(version: String, build: String, os: String, architecture: String) -> String {
        var lines = ["IOTPower \(version) (\(build))", tr("\(os) · \(architecture)"), ""]
        if entries.isEmpty { lines.append(tr("本次运行还没有采集事件。")) }
        let timestamps = ISO8601DateFormatter()
        for entry in entries {
            var line = tr("\(timestamps.string(from: entry.time))  \(localizedLabel(entry.phase.rawValue)) · \(localizedLabel(entry.identity.transport.rawValue))")
            line += tr(" · 型号 \(entry.identity.model?.rawValue ?? tr("待识别"))")
            line += tr(" · 固件 \(entry.version ?? tr("未读到"))")
            if let samples = entry.samples { line += tr(" · 采样 \(samples) 点") }
            if let dropped = entry.dropped { line += tr(" · 丢帧 \(dropped)") }
            if let code = entry.errorCode { line += tr(" · \(code)") }
            if let reason = entry.stopReason { line += tr(" · \(reason.description)") }
            if let outputShutdown = entry.outputShutdown { line += tr(" · \(outputShutdown.description)") }
            lines.append(line)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    nonisolated static func code(_ error: Error) -> String {
        if let usb = error as? USBError, case .library(let code) = usb { return "libusb/\(code)" }
        let nsError = error as NSError
        return "\(nsError.domain)/\(nsError.code)"
    }
}

struct CaptureDiagnosticsView: View {
    @EnvironmentObject private var diagnostics: CaptureDiagnostics
    @State private var message: String?

    private var report: String {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return diagnostics.report(version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—",
                                  build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—",
                                  os: ProcessInfo.processInfo.operatingSystemVersionString, architecture: architecture)
    }

    var body: some View {
        let content = report
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("本次运行的连接与采集诊断")).font(.headline)
            ScrollView {
                Text(content).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .border(.quaternary)
            HStack {
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button(tr("复制")) { copy(report) }
                Button(tr("保存文本…")) { save(report) }
            }
        }
        .padding(20)
        .frame(minWidth: 600, minHeight: 360)
        .onChange(of: content) { _ in message = nil }
    }

    private func copy(_ content: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        message = pasteboard.setString(content, forType: .string) ? tr("已复制") : tr("无法复制诊断文本。")
    }

    private func save(_ content: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = tr("IOTPower-诊断.txt")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            message = tr("已保存")
        } catch { message = error.localizedDescription }
    }
}
