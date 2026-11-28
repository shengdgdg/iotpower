import SwiftUI

struct QuickStartView: View {
    @Environment(\.dismiss) private var dismiss
    let openExample: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("快速入门")).font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 10) {
                item(tr("连接仪表"), tr("使用仪表的 PC 端口接入 Mac。在「连接」中选择 USB 或 V1 串口，也可填写 TCP 地址。"))
                item(tr("打开已有记录"), tr("选择「文件 → 打开记录」，也可把记录拖到主窗口。"))
                item(tr("分析采样"), tr("拖出选区后查看「区间统计」。采集中先暂停画面，再用时间滑块回看。"))
                item(tr("保存结果"), tr("停止采集后，用「导出」保存记录、波形图或 PDF 报告。"))
                Divider()
                item(tr("⌘+ 滚动"), tr("以指针为中心缩放时间轴。直接滚动可平移，已有选区时缩放。"))
                item(tr("Z 或 X + 滚动"), tr("选择固定纵轴后，按住 Z 缩放纵轴，按住 X 平移纵轴。"))
                item(tr("⌘+ 点击"), tr("查看指针附近采样点的记录时间。"))
                item("⌥← / ⌥→", tr("把选中的端点提前或延后 1 毫秒。"))
            }
            HStack {
                if let openExample { Button(tr("打开演示记录"), action: openExample) }
                Spacer()
                Button(tr("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 550)
    }

    private func item(_ title: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).fontWeight(.medium).frame(width: 118, alignment: .leading)
            Text(text).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }
}
