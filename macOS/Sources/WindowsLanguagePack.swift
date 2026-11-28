import Foundation

struct WindowsLanguagePack: Codable, Equatable {
    static let preferenceKey = "windowsLanguagePack"
    static let active = decode(UserDefaults.standard.data(forKey: preferenceKey) ?? Data())
    private static let maximumFileBytes = 512 * 1024
    private static let xaml = "http://schemas.microsoft.com/winfx/2006/xaml"
    private static let presentation = "http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    private static let stringNamespaces: Set<String> = [xaml, "clr-namespace:System;assembly=mscorlib",
                                                       "clr-namespace:System;assembly=System.Runtime"]

    let filename: String
    let labels: [String: String]

    static func decode(_ data: Data) -> Self? {
        try? PropertyListDecoder().decode(Self.self, from: data)
    }

    static func read(_ url: URL) throws -> Self {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maximumFileBytes + 1) ?? Data()
        return try parse(data, filename: url.lastPathComponent)
    }

    static func parse(_ data: Data, filename: String) throws -> Self {
        guard data.count <= maximumFileBytes else { throw WindowsLanguageError.fileTooLarge }
        let encoding: String.Encoding
        switch Array(data.prefix(2)) {
        case [0xff, 0xfe], [0xfe, 0xff]: encoding = .utf16
        case [0x3c, 0x00]: encoding = .utf16LittleEndian
        case [0x00, 0x3c]: encoding = .utf16BigEndian
        default: encoding = .utf8
        }
        guard let text = String(data: data, encoding: encoding), !text.contains("\0"),
              !text.contains("<!DOCTYPE"),
              let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace]),
              document.dtd == nil,
              let root = document.rootElement(), root.localName == "ResourceDictionary", root.uri == presentation,
              root.attribute(forName: "Source") == nil else { throw WindowsLanguageError.invalidDictionary }

        var labels: [String: String] = [:]
        var seen: Set<String> = []
        for node in root.children ?? [] where node.kind == .element {
            guard let element = node as? XMLElement, element.localName == "String",
                  let namespace = element.uri, stringNamespaces.contains(namespace),
                  !(element.children ?? []).contains(where: { $0.kind == .element }),
                  let key = element.attribute(forLocalName: "Key", uri: xaml)?.stringValue, !key.isEmpty
            else { throw WindowsLanguageError.invalidDictionary }
            guard seen.insert(key).inserted else { throw WindowsLanguageError.duplicateKey(key) }
            guard let targets = destinations[key],
                  let value = element.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            for target in targets { labels[target] = value }
        }
        guard !labels.isEmpty else { throw WindowsLanguageError.noSupportedLabels }
        return Self(filename: filename, labels: labels)
    }

    // IDs and meanings verified against the three string tables shipped in Windows 2.2.1.2.
    // One source key can label multiple Mac entry points for the same action.
    private static let destinations: [String: [String]] = [
        "AboutHomepage": ["合宙仪表官网"],
        "AnalysisAverage": ["平均", "平均值"],
        "AnalysisEnergy": ["电量"],
        "AnalysisMax": ["最大值"],
        "AnalysisMin": ["最小值"],
        "AnalysisThisArea": ["选区"],
        "Apply": ["应用"],
        "Cancel": ["取消"],
        "ClearData": ["清空记录", "清空记录…"],
        "ConnectButton": ["连接", "连接仪表"],
        "CurrentTextBlock": ["电流"],
        "DataTypeTextHistory": ["历史", "历史记录"],
        "DeviceSetApply": ["应用到仪表"],
        "DeviceSetMaxCurrent": ["设定限流", "设定限流（mA）"],
        "DeviceSetMaxVoltage": ["设定电压", "设定电压（V）"],
        "DeviceSetOutpotOn": ["开启输出"],
        "DeviceSetSetStatus": ["仪表状态…"],
        "Energy": ["能量"],
        "ExportButton": ["导出"],
        "ExportEXEFile": ["Windows 自执行记录…"],
        "ExportIotpowerFile": ["IOTPower 记录 (.iotpl)"],
        "GettingDeviceStatus": ["正在读取仪表状态…"],
        "ImportButton": ["打开记录", "打开记录…"],
        "ImportThisFile": ["打开整段"],
        "NextIntersection": ["下一个交点"],
        "No": ["否"],
        "Nodata": ["所选区间没有采样点。"],
        "NowShowInstantaneous": ["瞬时采样"],
        "Ok": ["好"],
        "PlotVoltage": ["电压（V）"],
        "PointTime": ["采样时间"],
        "PowerTextBlock": ["功率"],
        "PreviousIntersection": ["上一个交点"],
        "ReportPDFBatteryEnergy": ["电池容量（mAh）"],
        "ReportPDFBatteryVoltage": ["电池电压（V）"],
        "ReportPDFButton": ["导出功耗报告", "PDF 报告…"],
        "ReportPDFProduct": ["产品名称"],
        "SamplesCacheType": ["采集缓存"],
        "SamplesCacheTypeFile": ["磁盘缓存"],
        "SamplesCacheTypeRAM": ["内存缓存"],
        "ScriptClearLogButton": ["清空日志"],
        "ScriptFolderButton": ["在 Finder 中显示脚本目录"],
        "ScriptNewFileButton": ["新建脚本…", "新建 Lua 脚本"],
        "ScriptRefreshButton": ["刷新列表"],
        "ScriptRunButton": ["运行"],
        "ScriptSaveFileButton": ["保存"],
        "ScriptStopButton": ["停止"],
        "ScriptsTab": ["脚本", "脚本工作台"],
        "SetBatterySetButton": ["写入电池曲线"],
        "SetBatteryVoltages": ["电池曲线", "电池曲线…"],
        "SetReferenceCurrent": ["设置电流参考线…"],
        "SetStartupImage": ["开机画面"],
        "SetStartupImageBgColor": ["背景色"],
        "SettingCurrentRangeAreaColor": ["电流最小至最大范围"],
        "SettingPageAutoSave": ["自动保存分段"],
        "SettingPageCurrentColor": ["电流数字"],
        "SettingPageCurrentShadowColor": ["电流填充"],
        "SettingPageCurrentWaveColor": ["电流线"],
        "SettingPageFirmwareVersion": ["仪表版本"],
        "SettingPageGuide": ["快速入门", "快速入门…"],
        "SettingPageVoltageColor": ["电压数字"],
        "SettingPageVoltageWaveColor": ["电压线"],
        "ShareWaveTab": ["原版波形分享网站"],
        "ThemeAuto": ["跟随系统"],
        "ThemeDark": ["深色"],
        "ThemeLight": ["浅色"],
        "ThemeText": ["外观"],
        "ToggleAdjustOff": ["按记录最大值"],
        "ToggleAdjustOn": ["自适应"],
        "ToggleDataWin": ["显示读数浮窗"],
        "ToggleFixedY": ["固定纵轴"],
        "ToggleLogY": ["对数"],
        "UartOpenPortFailed": ["采集失败"],
        "VoltageTextBlock": ["电压"],
        "WaveTabItem": ["波形"],
        "Yes": ["是"],
    ]
}

enum WindowsLanguageError: LocalizedError {
    case fileTooLarge, invalidDictionary, noSupportedLabels, duplicateKey(String)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge: return tr("语言文件超过 512 KB。")
        case .invalidDictionary: return tr("请选择只包含字符串的 Windows XAML 语言文件。")
        case .noSupportedLabels: return tr("这个语言文件没有 Mac 版支持的文案。")
        case .duplicateKey(let key): return tr("语言文件中重复定义了 \(key)。")
        }
    }
}
