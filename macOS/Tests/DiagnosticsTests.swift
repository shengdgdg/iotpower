import Foundation

struct DiagnosticsTests {
    @MainActor
    static func run() {
        let diagnostics = CaptureDiagnostics()
        let socket = CaptureIdentity(transport: .tcp, model: nil)
        let usb = CaptureIdentity(transport: .usb, model: .cc)
        let report: () -> String = {
            diagnostics.report(version: "0.8.0", build: "8", os: "macOS", architecture: "arm64")
        }
        precondition(report().contains("本次运行还没有采集事件"))
        for second in 0..<55 {
            diagnostics.append(CaptureDiagnosticEntry(phase: .connecting, identity: socket,
                                                      time: Date(timeIntervalSince1970: Double(second))))
        }
        diagnostics.append(CaptureDiagnosticEntry(phase: .failed, identity: usb, version: "1.3.2", samples: 519,
                                                  dropped: 2, errorCode: CaptureDiagnostics.code(USBError.library(-4))))
        precondition(diagnostics.entries.count == 50 && diagnostics.entries.first?.time == Date(timeIntervalSince1970: 6))
        let text = report()
        precondition(text.contains("IOTPower 0.8.0 (8)") && text.contains("采集错误 · USB · 型号 CC · 固件 1.3.2"))
        precondition(text.contains("采样 519 点 · 丢帧 2 · libusb/-4") && text.contains("TCP · 型号 待识别 · 固件 未读到"))
        precondition(CaptureConnectionPhase.ending(userStopped: true, hasError: false) == .stopped)
        precondition(CaptureConnectionPhase.ending(userStopped: false, hasError: false) == .ended)
        precondition(CaptureConnectionPhase.ending(userStopped: true, hasError: true) == .failed)
        precondition(CaptureConnectionPhase.ending(userStopped: true, hasError: false, automatic: true) == .automaticStop)
        diagnostics.append(CaptureDiagnosticEntry(phase: .automaticStop, identity: CaptureIdentity(transport: .usb, model: .pro),
                                                  stopReason: .timer, outputShutdown: .unconfirmed(.timeout)))
        diagnostics.append(CaptureDiagnosticEntry(phase: .automaticStop, identity: CaptureIdentity(transport: .serial, model: .v1),
                                                  stopReason: .timer, outputShutdown: .confirmed))
        precondition(report().contains("定时到期 · 自动停止后未能确认输出关闭"))
        precondition(report().contains("定时到期 · 仪表已确认输出关闭"))
        precondition(WaveformColor.rgb("#0084FF") == 0x0084ff && WaveformColor.rgb("bad") == nil)
        precondition(WaveformColor.hex(WaveformColor.color("F83F93")) == "F83F93")
        precondition(WaveformColor.hex(WaveformColor.argbColor("5A0084FF"), includingAlpha: true) == "5A0084FF")
        precondition(WaveformPreferences.bounds(lower: -5, upper: 9) == -5...9)
        precondition(WaveformPreferences.bounds(lower: 2, upper: 1) == nil)
        precondition(WaveformStyle(reducedDrawing: true).columns(for: 759) == 379)
        print("PASS: local diagnostic report, bounded event history, waveform preferences and reduced drawing")
    }
}
