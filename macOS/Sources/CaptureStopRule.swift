import Foundation
import SwiftUI

enum CaptureStopReason: Equatable {
    case timer
    case belowLimit(measured: Double, limit: Double)
    case aboveLimit(measured: Double, limit: Double)

    var description: String {
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...9))
        switch self {
        case .timer: return tr("定时到期")
        case .belowLimit(let measured, let limit): return tr("电流 \(measured.formatted(format)) mA 低于下限 \(limit.formatted(format)) mA")
        case .aboveLimit(let measured, let limit): return tr("电流 \(measured.formatted(format)) mA 高于上限 \(limit.formatted(format)) mA")
        }
    }
}

struct CaptureStopRule: Equatable {
    var seconds: Double?
    var current: ClosedRange<Double>?

    var enabled: Bool { seconds != nil || current != nil }

    func triggered(by samples: [Reading]) -> CaptureStopReason? {
        guard let current,
              let reading = samples.first(where: { !current.contains($0.current) }) else { return nil }
        return reading.current < current.lowerBound
            ? .belowLimit(measured: reading.current, limit: current.lowerBound)
            : .aboveLimit(measured: reading.current, limit: current.upperBound)
    }

    static func validated(seconds: String?, lower: String?, upper: String?) throws -> Self {
        func number(_ text: String?) -> Double? {
            text.flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        var rule = Self()
        if seconds != nil {
            guard let value = number(seconds), value.isFinite, value > 0, value < Double(Int64.max) else {
                throw CaptureStopRuleError.invalidDuration
            }
            rule.seconds = value
        }
        if lower != nil || upper != nil {
            guard let minimum = number(lower), let maximum = number(upper),
                  minimum.isFinite, maximum.isFinite, minimum <= maximum else {
                throw CaptureStopRuleError.invalidRange
            }
            rule.current = minimum...maximum
        }
        return rule
    }
}

enum CaptureStopRuleError: LocalizedError {
    case invalidDuration, invalidRange

    var errorDescription: String? {
        switch self {
        case .invalidDuration: return tr("请输入大于零的有效时间。")
        case .invalidRange: return tr("请输入有效的电流上下限，下限须小于或等于上限。")
        }
    }
}

struct CaptureStopRuleSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var timer: Bool
    @State private var seconds: String
    @State private var threshold: Bool
    @State private var lower: String
    @State private var upper: String
    @State private var validationError: String?
    let shutsDownOutput: Bool
    let apply: (CaptureStopRule) -> Void

    init(rule: CaptureStopRule, shutsDownOutput: Bool, apply: @escaping (CaptureStopRule) -> Void) {
        _timer = State(initialValue: rule.seconds != nil)
        _seconds = State(initialValue: rule.seconds.map { String($0) } ?? "60")
        _threshold = State(initialValue: rule.current != nil)
        _lower = State(initialValue: rule.current.map { String($0.lowerBound) } ?? "")
        _upper = State(initialValue: rule.current.map { String($0.upperBound) } ?? "")
        self.shutsDownOutput = shutsDownOutput
        self.apply = apply
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("自动停止采集")).font(.title3.weight(.semibold))
            Text(shutsDownOutput ? tr("触发后会保留记录，请求仪表关闭输出并读取状态，然后结束连接。")
                                : tr("触发后会结束采集并保留记录。"))
                .font(.callout).foregroundStyle(.secondary)
            Toggle(tr("定时停止"), isOn: $timer)
            if timer {
                TextField(tr("应用后经过的时间（秒）"), text: $seconds)
                    .accessibilityLabel(tr("应用后经过的时间（秒）"))
            }
            Toggle(tr("电流超出范围时停止"), isOn: $threshold)
            if threshold {
                TextField(tr("电流下限（mA）"), text: $lower).accessibilityLabel(tr("电流下限（mA）"))
                TextField(tr("电流上限（mA）"), text: $upper).accessibilityLabel(tr("电流上限（mA）"))
            }
            if let validationError {
                Text(validationError).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(tr("取消"), role: .cancel) { dismiss() }
                Button(tr("应用"), action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 420)
        .textFieldStyle(.roundedBorder)
    }

    private func save() {
        do {
            apply(try CaptureStopRule.validated(seconds: timer ? seconds : nil,
                                                lower: threshold ? lower : nil, upper: threshold ? upper : nil))
            dismiss()
        } catch {
            validationError = error.localizedDescription
        }
    }
}
