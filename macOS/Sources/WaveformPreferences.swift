import AppKit
import SwiftUI

struct WaveformStyle {
    var line = Color.accentColor
    var selection = Color.accentColor
    var reducedDrawing = false
    var fill: Color? = nil
    var range: Color? = nil

    var fillGradient: Gradient? {
        fill.map { Gradient(colors: [$0.opacity(0.36), $0.opacity(0.03)]) }
    }

    func columns(for width: Int) -> Int {
        max(1, reducedDrawing ? width / 2 : width)
    }
}

enum WaveformColor {
    static func rgb(_ hex: String) -> UInt32? {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.utf8.count == 6 else { return nil }
        return UInt32(digits, radix: 16)
    }

    static func color(_ hex: String) -> Color {
        guard let value = rgb(hex) else { return .accentColor }
        return color(value, alpha: 1)
    }

    static func argbColor(_ hex: String) -> Color {
        guard hex.utf8.count == 8, let value = UInt32(hex, radix: 16) else { return .clear }
        return color(value, alpha: Double(value >> 24) / 255)
    }

    private static func color(_ value: UInt32, alpha: Double) -> Color {
        Color(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
              blue: Double(value & 255) / 255, opacity: alpha)
    }

    static func hex(_ color: Color, includingAlpha: Bool = false) -> String? {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func component(_ value: CGFloat) -> Int { Int((max(0, min(1, value)) * 255).rounded()) }
        let channels = String(format: "%02X%02X%02X", component(rgb.redComponent), component(rgb.greenComponent), component(rgb.blueComponent))
        return includingAlpha ? String(format: "%02X", component(rgb.alphaComponent)) + channels : channels
    }
}

struct WaveformPreferences: DynamicProperty {
    @AppStorage("waveformCurrentColor") var currentColor = "0084FF"
    @AppStorage("waveformVoltageColor") var voltageColor = "F83F93"
    @AppStorage("waveformPowerColor") var powerColor = "259B87"
    @AppStorage("waveformSelectionColor") var selectionColor = "0084FF"
    @AppStorage("waveformCurrentFillEnabled") var currentFillEnabled = true
    @AppStorage("waveformCurrentFillColor") var currentFillColor = "009FFF"
    @AppStorage("waveformCurrentRangeColor") var currentRangeColor = "5A0084FF"
    @AppStorage("waveformReducedDrawing") var reducedDrawing = false
    @AppStorage("waveformDefaultAxis") var axis = WaveformAxis.adaptive
    @AppStorage("waveformFixedLower") var lower = 0.0
    @AppStorage("waveformFixedUpper") var upper = 100.0

    var fixedBounds: ClosedRange<Double> { Self.bounds(lower: lower, upper: upper) ?? 0...100 }

    static func bounds(lower: Double, upper: Double) -> ClosedRange<Double>? {
        guard lower.isFinite, upper.isFinite, abs(lower) < 1e100, abs(upper) < 1e100, upper > lower else { return nil }
        return lower...upper
    }

    func style(for signal: Signal) -> WaveformStyle {
        let line: String
        switch signal {
        case .current: line = currentColor
        case .voltage: line = voltageColor
        case .power: line = powerColor
        }
        return WaveformStyle(line: WaveformColor.color(line), selection: WaveformColor.color(selectionColor),
                             reducedDrawing: reducedDrawing,
                             fill: signal == .current && currentFillEnabled ? WaveformColor.color(currentFillColor) : nil,
                             range: signal == .current ? WaveformColor.argbColor(currentRangeColor) : nil)
    }

    func reset() {
        currentColor = "0084FF"
        voltageColor = "F83F93"
        powerColor = "259B87"
        selectionColor = "0084FF"
        currentFillEnabled = true
        currentFillColor = "009FFF"
        currentRangeColor = "5A0084FF"
        reducedDrawing = false
        axis = .adaptive
        lower = 0
        upper = 100
    }
}

struct WaveformSettings: View {
    private var preferences = WaveformPreferences()

    var body: some View {
        Form {
            Picker(tr("默认纵轴"), selection: preferences.$axis) {
                ForEach(WaveformAxis.allCases) { Text(localizedLabel($0.rawValue)).tag($0) }
            }
            if preferences.axis == .fixed {
                TextField(tr("固定下限"), value: preferences.$lower, format: .number)
                TextField(tr("固定上限"), value: preferences.$upper, format: .number)
                if WaveformPreferences.bounds(lower: preferences.lower, upper: preferences.upper) == nil {
                    Text(tr("请输入有效上下限。当前采用 0–100。")).foregroundStyle(.secondary)
                }
            }
            StoredColorPicker(tr("电流线"), hex: preferences.$currentColor)
            StoredColorPicker(tr("电压线"), hex: preferences.$voltageColor)
            StoredColorPicker(tr("功率线"), hex: preferences.$powerColor)
            StoredColorPicker(tr("选区"), hex: preferences.$selectionColor)
            Toggle(tr("填充电流线下方"), isOn: preferences.$currentFillEnabled)
            StoredColorPicker(tr("电流填充"), hex: preferences.$currentFillColor).disabled(!preferences.currentFillEnabled)
            StoredColorPicker(tr("电流最小至最大范围"), hex: preferences.$currentRangeColor, supportsOpacity: true)
            Toggle(tr("降低绘图密度"), isOn: preferences.$reducedDrawing)
            Button(tr("恢复波形默认设置"), action: preferences.reset)
        }.padding(22)
    }
}

struct StoredColorPicker: View {
    let title: String
    let hex: Binding<String>
    let supportsOpacity: Bool

    init(_ title: String, hex: Binding<String>, supportsOpacity: Bool = false) {
        self.title = title
        self.hex = hex
        self.supportsOpacity = supportsOpacity
    }

    var body: some View {
        ColorPicker(title, selection: Binding(get: {
            supportsOpacity ? WaveformColor.argbColor(hex.wrappedValue) : WaveformColor.color(hex.wrappedValue)
        }, set: {
            if let encoded = WaveformColor.hex($0, includingAlpha: supportsOpacity) { hex.wrappedValue = encoded }
        }), supportsOpacity: supportsOpacity)
    }
}
