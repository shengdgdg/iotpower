import Charts
import SwiftUI

struct BatteryCurveView: View {
    private struct Draft: Codable {
        var voltages = BatteryCurve.defaultVoltages.map(String.init)
        var capacity = "100"
        var unit = BatteryCurve.Unit.wattHours
    }

    @AppStorage("batteryCurveDraft") private var saved = Data()
    @State private var validation: String?
    var busy = false
    var apply: ((BatteryCurve) -> Void)? = nil

    private var draft: Draft {
        guard let value = try? JSONDecoder().decode(Draft.self, from: saved),
              value.voltages.count == BatteryCurve.defaultVoltages.count else { return Draft() }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let values = draft
            Chart {
                ForEach(values.voltages.indices, id: \.self) { index in
                    if let voltage = parsedVoltage(values.voltages[index]) {
                        LineMark(x: .value(tr("曲线位置（%）"), index * 10), y: .value(tr("电压（mV）"), voltage))
                        PointMark(x: .value(tr("曲线位置（%）"), index * 10), y: .value(tr("电压（mV）"), voltage))
                    }
                }
            }
            .chartXScale(domain: 0...100)
            .chartXAxisLabel(tr("曲线位置（%）"))
            .chartYAxisLabel(tr("电压（mV）"))
            .frame(height: 134)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), alignment: .leading, spacing: 7) {
                ForEach(values.voltages.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(index * 10)%").font(.caption).foregroundStyle(.secondary)
                        TextField("mV", text: Binding(get: { draft.voltages[index] }, set: { value in
                            update { $0.voltages[index] = value }
                        }))
                        .accessibilityLabel(tr("位置 \(index * 10)% 的电压（mV）"))
                    }
                }
            }
            HStack {
                Text(tr("电池容量"))
                TextField(tr("电池容量"), text: Binding(get: { draft.capacity }, set: { value in update { $0.capacity = value } }))
                    .frame(width: 100)
                Picker(tr("容量单位"), selection: Binding(get: { draft.unit }, set: { unit in update { $0.unit = unit } })) {
                    ForEach(BatteryCurve.Unit.allCases, id: \.self) { unit in Text(unit.rawValue).tag(unit) }
                }.labelsHidden().frame(width: 85)
                Spacer()
                Button(tr("恢复默认曲线")) { update { $0 = Draft() } }
            }
            if let validation { Text(validation).font(.callout).foregroundStyle(.secondary) }
            if let apply {
                Button(tr("写入 Pro…")) { validate(then: apply) }.buttonStyle(.borderedProminent)
            } else {
                Button(tr("检查电池曲线")) { validate(then: nil) }
                Text(tr("草稿存于本机。连接 Pro 后，可从采集窗口写入仪表。"))
                    .foregroundStyle(.secondary).font(.caption)
            }
        }
        .textFieldStyle(.roundedBorder)
        .disabled(busy)
    }

    private func parsedVoltage(_ text: String) -> Int? {
        guard let voltage = Int(text.trimmingCharacters(in: .whitespaces)), (0...5000).contains(voltage) else { return nil }
        return voltage
    }

    private func update(_ change: (inout Draft) -> Void) {
        var value = draft
        change(&value)
        if let encoded = try? JSONEncoder().encode(value) { saved = encoded }
        validation = nil
    }

    private func validate(then apply: ((BatteryCurve) -> Void)?) {
        let draft = draft
        let capacity = Float(draft.capacity.trimmingCharacters(in: .whitespaces)) ?? .nan
        do {
            let curve = try BatteryCurve(millivolts: draft.voltages.compactMap(parsedVoltage), capacity: capacity, unit: draft.unit)
            validation = apply == nil ? tr("电池曲线通过检查。") : nil
            apply?(curve)
        } catch {
            validation = error.localizedDescription
        }
    }
}

struct ProBatteryCurveSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var curve: BatteryCurve?
    @State private var confirming = false
    @State private var writing = false
    @State private var message: String?
    let control: CaptureControl

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(tr("Pro 电池曲线")).font(.title3.weight(.semibold))
            BatteryCurveView(busy: writing) { value in
                curve = value
                confirming = true
            }
            HStack {
                if writing { ProgressView(tr("正在等待电池曲线应答…")).controlSize(.small) }
                if let message { Text(message).font(.callout) }
                Spacer()
                Button(tr("完成")) { dismiss() }.disabled(writing).keyboardShortcut(.cancelAction)
            }
        }
        .padding(24).frame(width: 515)
        .interactiveDismissDisabled(writing)
        .confirmationDialog(tr("向 Pro 仪表写入电池曲线？"), isPresented: $confirming) {
            Button(tr("写入电池曲线"), action: send)
            Button(tr("取消"), role: .cancel) { curve = nil }
        }
    }

    private func send() {
        guard let curve else { return }
        guard control.isActive else { message = BatteryCurveError.disconnected.localizedDescription; return }
        guard let id = control.beginBatteryChange(curve) else { message = BatteryCurveError.busy.localizedDescription; return }
        self.curve = nil
        writing = true
        message = nil
        Task {
            for _ in 0..<23 {
                try? await Task.sleep(for: .milliseconds(100))
                if let result = control.batteryChangeResult(id) {
                    complete(result)
                    return
                }
            }
            control.failBatteryChange(id, error: .timeout)
            complete(control.batteryChangeResult(id) ?? .failure(.timeout))
        }
    }

    private func complete(_ result: Result<Void, BatteryCurveError>) {
        writing = false
        switch result {
        case .success: message = tr("已收到 Pro 的电池曲线应答。")
        case .failure(let error): message = error.localizedDescription
        }
    }
}
