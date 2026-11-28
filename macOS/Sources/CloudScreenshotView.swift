import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CloudScreenshotSnapshot {
    let png: Data
    let capturedAt: Date
}

struct CloudScreenshotView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var connectionName: String
    @State private var screenshots: [CloudScreenshot]?
    @State private var operation: Task<Void, Never>?
    @State private var confirmingUpload = false
    @State private var uploaded = false
    @State private var notice: String?
    @State private var failure: String?
    private let snapshot: CloudScreenshotSnapshot?
    private let canUpload: () -> Bool
    private let client: CloudScreenshotClient

    init(connectionName: String, snapshot: CloudScreenshotSnapshot?, canUpload: @escaping () -> Bool,
         client: CloudScreenshotClient = CloudScreenshotClient()) {
        _connectionName = State(initialValue: connectionName)
        self.snapshot = snapshot
        self.canUpload = canUpload
        self.client = client
    }

    private var identifier: CloudScreenshotID? { CloudScreenshotID(connectionName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("云截图")).font(.title3.weight(.semibold))
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                TextField(tr("原版连接名称"), text: $connectionName)
                    .textFieldStyle(.roundedBorder)
                    .disabled(operation != nil)
                Button(tr("刷新列表"), action: refresh).disabled(identifier == nil || operation != nil)
            }
            Text(tr("使用 Windows 客户端中的连接名称。V1 串口填写原版 COM 端口。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            list

            if let failure {
                Text(failure).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }

            HStack {
                if snapshot != nil {
                    Button(tr("上传窗口截图…")) { confirmingUpload = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(identifier == nil || operation != nil || uploaded || !canUpload())
                } else {
                    Text(tr("连接设备后可以上传窗口截图。")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if operation != nil { ProgressView().controlSize(.small).accessibilityLabel(tr("正在处理云截图")) }
                Button(tr("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 510)
        .onChange(of: connectionName) { _ in
            screenshots = nil
            failure = nil
            notice = nil
        }
        .onDisappear { operation?.cancel() }
        .confirmationDialog(tr("上传窗口截图？"), isPresented: $confirmingUpload, titleVisibility: .visible) {
            Button(tr("上传"), action: upload)
            Button(tr("取消"), role: .cancel) {}
        } message: {
            Text(tr("截图将发送到合宙云，连接名称为 \(identifier?.value ?? "")。"))
        }
    }

    private var list: some View {
        ScrollView {
            if let screenshots, !screenshots.isEmpty {
                LazyVStack(spacing: 0) {
                    ForEach(screenshots.indices, id: \.self) { index in
                        let screenshot = screenshots[index]
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(screenshot.filename).lineLimit(1)
                                Text(screenshot.capturedAt?.formatted(date: .abbreviated, time: .standard) ?? screenshot.time)
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button(tr("下载…")) { download(screenshot) }.disabled(operation != nil)
                                .accessibilityLabel(tr("下载 \(screenshot.filename)"))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        if index != screenshots.indices.last { Divider().padding(.leading, 12) }
                    }
                }
            } else {
                Text(screenshots == nil ? tr("输入连接名称后刷新列表。") : tr("此连接名称暂无云截图。"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 190)
            }
        }
        .frame(height: 190)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private func refresh() {
        guard let identifier else { return }
        perform {
            let entries = try await client.list(for: identifier)
            try Task.checkCancellation()
            screenshots = entries
        }
    }

    private func upload() {
        guard let identifier, let snapshot, !uploaded, canUpload() else { return }
        perform {
            try await client.upload(snapshot.png, for: identifier, capturedAt: snapshot.capturedAt)
            try Task.checkCancellation()
            uploaded = true
            notice = tr("截图已上传。刷新列表可查看结果。")
        }
    }

    private func download(_ screenshot: CloudScreenshot) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = screenshot.filename
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        perform {
            try await client.download(screenshot, to: destination)
            try Task.checkCancellation()
            notice = tr("已保存 \(destination.lastPathComponent)。")
        }
    }

    private func perform(_ body: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        failure = nil
        notice = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            do { try await body() }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
