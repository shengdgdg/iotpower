import SwiftUI

struct InstrumentStatusView: View {
    @Environment(\.dismiss) private var dismiss
    let model: OutputModel
    @Binding var status: InstrumentOutputStatus?
    @Binding var loading: Bool
    @Binding var timedOut: Bool
    @Binding var writing: Bool
    @Binding var message: String?
    let refresh: () -> Void
    let apply: (InstrumentOutputDraft) -> Void
    @State private var editing = false
    @State private var voltage = ""
    @State private var current = ""
    @State private var enabled = false
    @State private var validation: String?

    private var canEdit: Bool {
        guard let status, !timedOut else { return false }
        return model != .cc || (status.pps?.supported == true && status.state.enabled
            && status.pps?.millivolts != nil && status.pps?.milliamps != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("\(model.rawValue) 仪表状态")).font(.title3.weight(.semibold))
            if let status {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 9) {
                    if let pps = status.pps {
                        fact(tr("PPS 支持"), pps.supported ? tr("支持") : tr("未提供"))
                    }
                    if status.pps?.supported != false {
                        fact(tr("输出状态"), status.charging ? tr("充电") : (status.state.enabled ? tr("开启") : tr("关闭")))
                        fact(tr("设定电压"), "\(number(Double(status.state.millivolts) / 1000)) V")
                        fact(tr("设定限流"), "\(number(Double(status.state.microamps) / 1000)) mA")
                    }
                    if let range = status.pps?.millivolts {
                        fact(tr("PPS 电压范围"), "\(number(Double(range.lowerBound) / 1000))–\(number(Double(range.upperBound) / 1000)) V")
                    }
                    if let range = status.pps?.milliamps {
                        fact(tr("PPS 电流范围"), "\(range.lowerBound.formatted())–\(range.upperBound.formatted()) mA")
                    }
                }
                .monospacedDigit()
            } else if !loading {
                Text(timedOut ? tr("查询超时。尚未收到有效的仪表状态。") : tr("尚未收到有效的仪表状态。"))
                    .foregroundStyle(.secondary)
            }
            if timedOut, status != nil {
                Text(tr("本次查询超时，显示上次读回的值。")).font(.callout).foregroundStyle(.secondary)
            }
            if canEdit || writing {
                Divider()
                DisclosureGroup(tr("输出设定"), isExpanded: $editing) {
                    VStack(alignment: .leading, spacing: 10) {
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                            GridRow {
                                Text(tr("设定电压（V）"))
                                TextField(tr("设定电压（V）"), text: $voltage, prompt: Text(""))
                            }
                            GridRow {
                                Text(tr("设定限流（mA）"))
                                TextField(tr("设定限流（mA）"), text: $current, prompt: Text(""))
                            }
                        }
                        Toggle(tr("开启输出"), isOn: $enabled)
                        if let validation { Text(validation).font(.callout).foregroundStyle(.red) }
                        Button(tr("应用到仪表"), action: send)
                    }
                    .padding(.top, 10)
                    .textFieldStyle(.roundedBorder)
                    .disabled(loading || writing)
                }
                .onChange(of: editing) { if $0 { loadDraft() } }
            } else if model == .cc, status?.pps?.supported == true, status?.state.enabled == false {
                Text(tr("在仪表端启用 PPS 后，可应用输出设定。")).font(.callout).foregroundStyle(.secondary)
            }
            if let message { Text(message).font(.callout) }
            HStack {
                if writing {
                    ProgressView(tr("正在发送并读回输出…")).controlSize(.small)
                } else if loading {
                    ProgressView(tr("正在读取仪表状态…")).controlSize(.small)
                }
                Spacer()
                Button(tr("刷新"), action: refresh).disabled(loading || writing)
                Button(tr("完成")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(writing)
            }
        }
        .padding(24)
        .frame(width: 405, alignment: .leading)
        .interactiveDismissDisabled(writing)
    }

    private func loadDraft() {
        guard let status else { return }
        voltage = String(Double(status.state.millivolts) / 1000)
        current = String(Double(status.state.microamps) / 1000)
        enabled = status.state.enabled
        validation = nil
    }

    private func send() {
        guard let volts = Double(voltage.trimmingCharacters(in: .whitespaces)),
              let milliamps = Double(current.trimmingCharacters(in: .whitespaces)),
              volts.isFinite, milliamps.isFinite else {
            validation = tr("请输入有效电压和限流。")
            return
        }
        validation = nil
        apply(InstrumentOutputDraft(current: milliamps, voltage: volts, enabled: enabled))
    }

    private func fact(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...3)))
    }
}
