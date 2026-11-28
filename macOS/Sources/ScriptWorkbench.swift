import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ScriptWorkbench: View {
    private enum Source: String {
        case simulation = "模拟负载"
        case replay = "回放当前记录"
        case instrument = "当前仪表"
    }

    let recording: Recording?
    let instrument: LuaInstrumentSession?
    @Environment(\.dismiss) private var dismiss
    @State private var library: URL?
    @State private var resources: LuaResources?
    @State private var files: [URL] = []
    @State private var selected: URL?
    @State private var source = ""
    @State private var saved = LuaScriptFile(text: "")
    @State private var log = ""
    @State private var runner: LuaRunner?
    @State private var stopped = false
    @State private var dataSource = Source.simulation
    @State private var outputModel: OutputModel = .pro
    @State private var problem: String?

    private var dirty: Bool { source != saved.text }
    private var luaType: UTType { UTType(filenameExtension: "lua") ?? .plainText }
    private var sourceAvailable: Bool {
        switch dataSource {
        case .simulation: return true
        case .replay: return recording != nil
        case .instrument: return instrument != nil
        }
    }

    private var sourceDescription: String {
        switch dataSource {
        case .simulation: return tr("输出和采样在本机模拟。")
        case .replay: return recording == nil ? tr("当前没有可回放的记录。") : tr("采样来自当前记录，输出指令在本机模拟。")
        case .instrument:
            guard let instrument else { return tr("仪表连接已结束。") }
            return tr("连接到 \(instrument.model.rawValue)。脚本可以改变仪表输出。")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                sidebar.frame(minWidth: 160, idealWidth: 205, maxWidth: 290)
                editor.frame(minWidth: 480)
            }
        }
        .frame(width: 870, height: 590)
        .interactiveDismissDisabled(dirty || runner != nil)
        .task(initialize)
        .onDisappear { runner?.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            runner?.stop()
        }
        .alert(tr("脚本工作台"), isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button(tr("好"), role: .cancel) { problem = nil }
        } message: {
            Text(problem ?? "")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("Lua 脚本")).font(.headline)
                Text(sourceDescription)
                    .foregroundStyle(.secondary).font(.caption)
            }
            Spacer()
            if dataSource != .instrument {
                Picker(tr("模拟型号"), selection: $outputModel) {
                    ForEach(OutputModel.allCases, id: \.self) { model in
                        Text(model.rawValue).tag(model)
                    }
                }
                .fixedSize().disabled(runner != nil)
            }
            Picker(tr("数据源"), selection: $dataSource) {
                Text(localizedLabel(Source.simulation.rawValue)).tag(Source.simulation)
                if recording != nil || dataSource == .replay { Text(localizedLabel(Source.replay.rawValue)).tag(Source.replay) }
                if instrument != nil || dataSource == .instrument { Text(localizedLabel(Source.instrument.rawValue)).tag(Source.instrument) }
            }
            .fixedSize().disabled(runner != nil)
            if runner == nil {
                Button(tr("运行"), systemImage: "play.fill", action: run)
                    .buttonStyle(.borderedProminent)
                    .disabled(selected == nil || resources == nil || !sourceAvailable)
                    .keyboardShortcut("r", modifiers: .command)
            } else {
                Button(stopped ? tr("正在停止…") : tr("停止"), systemImage: "stop.fill") {
                    stopped = true
                    runner?.stop()
                }
                .buttonStyle(.borderedProminent)
                .disabled(stopped)
            }
            Button(tr("完成")) {
                if canClose() { dismiss() }
            }
        }
        .padding(16)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(tr("脚本文件")).font(.subheadline.weight(.semibold))
                Spacer()
                Menu {
                    Button(tr("新建脚本…"), action: newFile)
                    Button(tr("打开脚本…"), action: openFile)
                    Button(tr("刷新列表"), action: refresh)
                    Button(tr("在 Finder 中显示脚本目录")) {
                        if let library { NSWorkspace.shared.activateFileViewerSelecting([library]) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .accessibilityLabel(tr("管理脚本"))
                }.menuStyle(.borderlessButton)
            }
            .padding(12)
            List(files, id: \.self) { file in
                Button { select(file) } label: {
                    Label(file.lastPathComponent, systemImage: "doc.text")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(file == selected ? Color.accentColor.opacity(0.16) : Color.clear)
            }
            .listStyle(.sidebar)
        }
        .disabled(runner != nil)
    }

    private var editor: some View {
        VStack(spacing: 0) {
            HStack {
                Text(selected?.lastPathComponent ?? tr("选择一个脚本"))
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if dirty {
                    Text(tr("未保存")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(tr("保存"), action: { save() })
                    .disabled(!dirty || selected == nil || runner != nil)
                    .keyboardShortcut("s", modifiers: .command)
            }
            .padding(12)
            Divider()
            TextEditor(text: $source)
                .font(.system(size: 13, design: .monospaced))
                .disableAutocorrection(true)
                .accessibilityLabel(tr("脚本编辑器"))
                .disabled(selected == nil || runner != nil)
                .padding(8)
            Divider()
            HStack {
                Text(tr("运行日志")).font(.subheadline.weight(.medium))
                Spacer()
                Button(tr("清空日志")) { log = "" }.disabled(log.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            ScrollViewReader { proxy in
                ScrollView {
                    Text(log.isEmpty ? tr("运行脚本后将在这里显示输出。") : log)
                        .textSelection(.enabled)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(log.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    Color.clear.frame(height: 1).id("logEnd")
                }
                .onChange(of: log) { _ in proxy.scrollTo("logEnd", anchor: .bottom) }
            }
            .frame(height: 150)
            .background(Color(nsColor: .controlBackgroundColor))
        }
    }

    @MainActor
    private func initialize() async {
        guard library == nil else { return }
        do {
            let resources = try LuaResources.bundled()
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let library = support.appendingPathComponent("local.iotpower.monitor/Scripts", isDirectory: true)
            try FileManager.default.createDirectory(at: library.appendingPathComponent("require", isDirectory: true),
                                                   withIntermediateDirectories: true)
            try resources.installExamples(in: library)
            self.library = library
            self.resources = resources
            refresh()
            select(library.appendingPathComponent("示例.lua"))
        } catch {
            problem = error.localizedDescription
        }
    }

    private func refresh() {
        guard let library else { return }
        do {
            let entries = try FileManager.default.contentsOfDirectory(at: library,
                                                                       includingPropertiesForKeys: [.isRegularFileKey],
                                                                       options: [.skipsHiddenFiles])
            let external = files.filter { $0.deletingLastPathComponent() != library }
            files = (entries.filter {
                $0.pathExtension.lowercased() == "lua"
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            } + external).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func select(_ file: URL) {
        guard selected != file, canClose() else { return }
        do {
            let script = try LuaScriptFile(contentsOf: file)
            if !files.contains(file) { files.append(file) }
            source = script.text
            saved = script
            selected = file
        } catch {
            problem = error.localizedDescription
        }
    }

    private func newFile() {
        guard canClose(), let library else { return }
        let panel = NSSavePanel()
        panel.title = tr("新建 Lua 脚本")
        panel.directoryURL = library
        panel.allowedContentTypes = [luaType]
        panel.nameFieldStringValue = tr("未命名.lua")
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            try Data("-- Lua 5.3\n".utf8).write(to: file, options: .withoutOverwriting)
            refresh()
            select(file)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [luaType]
        panel.directoryURL = library
        guard panel.runModal() == .OK, let file = panel.url else { return }
        select(file)
    }

    @discardableResult
    private func save() -> Bool {
        guard let selected else { return false }
        do {
            if try Data(contentsOf: selected) != saved.bytes {
                let alert = NSAlert()
                alert.messageText = tr("脚本文件已在外部更改")
                alert.informativeText = tr("覆盖会替换磁盘中的内容。")
                alert.addButton(withTitle: tr("取消"))
                alert.addButton(withTitle: tr("覆盖"))
                guard alert.runModal() == .alertSecondButtonReturn else { return false }
            }
            let updated = LuaScriptFile(text: source)
            try updated.bytes.write(to: selected, options: .atomic)
            saved = updated
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }

    private func canClose() -> Bool {
        guard dirty else { return true }
        let alert = NSAlert()
        alert.messageText = tr("保存对当前脚本的更改？")
        alert.addButton(withTitle: tr("保存"))
        alert.addButton(withTitle: tr("取消"))
        alert.addButton(withTitle: tr("放弃更改"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return save()
        case .alertThirdButtonReturn:
            source = saved.text
            return true
        default: return false
        }
    }

    private func run() {
        guard runner == nil, sourceAvailable, let selected, let library, let resources else { return }
        let runner = LuaRunner()
        self.runner = runner
        stopped = false
        let script = source
        let replay = dataSource == .replay ? recording : nil
        let live = dataSource == .instrument ? instrument : nil
        let model = outputModel
        let modules = library.appendingPathComponent("require", isDirectory: true)
        if let live {
            appendLog(tr("当前仪表 \(live.model.rawValue)\n"))
        } else {
            appendLog(tr("模拟型号 \(model.rawValue)\(replay == nil ? "" : tr("，回放当前记录"))\n"))
        }
        Task.detached(priority: .userInitiated) {
            let result = await runner.run(script: script, file: selected, resources: resources, modules: modules,
                                          replay: replay, outputModel: model, instrument: live) { text in
                appendLog(text)
            } onRequest: { request in
                if stopped { return nil }
                return await ScriptRequests.handle(request, directory: selected.deletingLastPathComponent())
            }
            await MainActor.run {
                switch result {
                case .finished: appendLog(tr("运行结束\n"))
                case .stopped: appendLog(tr("已停止\n"))
                case .failed(let message): appendLog(message + "\n")
                }
                self.runner = nil
                stopped = false
            }
        }
    }

    private func appendLog(_ text: String) {
        log += text
        if log.count > 80_000 { log = String(log.suffix(80_000)) }
    }
}
