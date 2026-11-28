import Foundation

struct LocalizationTests {
    static func run(app: URL) throws {
        guard let bundle = Bundle(url: app) else { preconditionFailure("missing application bundle") }
        let source = try catalog(.simplifiedChinese, in: bundle)
        let tokens = try NSRegularExpression(pattern: #"\{[1-9][0-9]*\}"#)
        func placeholders(in text: String) -> [String] {
            tokens.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                Range(match.range, in: text).map { String(text[$0]) }
            }.sorted()
        }
        for language in AppLanguage.allCases {
            let translations = try catalog(language, in: bundle)
            precondition(Set(translations.keys) == Set(source.keys))
            for (key, translated) in translations {
                precondition(!translated.isEmpty && placeholders(in: key) == placeholders(in: translated), key)
                if language == .english {
                    precondition(translated.range(of: #"\p{Unified_Ideograph}"#, options: .regularExpression) == nil, key)
                }
            }
        }
        let english = AppLocalization(language: .english, resources: bundle)
        let traditional = AppLocalization(language: .traditionalChinese, resources: bundle)
        let simplified = AppLocalization(language: .simplifiedChinese, resources: bundle)
        precondition(english.label("打开记录…") == "Open Recording…")
        precondition(english.label(Signal.current.rawValue) == "Current")
        precondition(traditional.label("读取设备固件版本") == "讀取裝置韌體版本")
        precondition(simplified.label("读取设备固件版本") == "读取设备固件版本")
        precondition(english.message("最近 \(10) 秒\("Current")") == "Current over the last 10 s")
        precondition(english.message("最近 \(10) 秒\("{1}")") == "{1} over the last 10 s")
        precondition(english.message("运行结束\n") == "Run finished\n")
        precondition(english.label("unlisted-key") == "unlisted-key")
        try windowsLanguagePack(in: bundle, source: source)
        print("PASS: three bundle localizations, matching coverage, placeholder order, newlines and fallback")
    }

    private static func windowsLanguagePack(in bundle: Bundle, source: [String: String]) throws {
        let root = """
        <ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
            xmlns:key="http://schemas.microsoft.com/winfx/2006/xaml"
            xmlns:s="clr-namespace:System;assembly=mscorlib">
        """
        let sample = root + """
            <s:String key:Key="ConnectButton">Verbinden</s:String>
            <s:String key:Key="ImportButton">Aufzeichnung &amp; öffnen</s:String>
            <s:String key:Key="ScriptRunButton"><![CDATA[Ausführen]]></s:String>
            <key:String key:Key="ThemeDark">Dunkel</key:String>
            <s:String key:Key="Cancel">   </s:String>
            <s:String key:Key="WindowsOnly">Ignored</s:String>
        </ResourceDictionary>
        """
        let pack = try WindowsLanguagePack.parse(Data(sample.utf8), filename: "Deutsch.xaml")
        precondition(pack.filename == "Deutsch.xaml" && pack.labels.count == 6)
        precondition(pack.labels.keys.allSatisfy { source[$0] != nil })
        let localization = AppLocalization(language: .english, resources: bundle, overrides: pack.labels)
        precondition(localization.label("连接") == "Verbinden" && localization.label("打开记录…") == "Aufzeichnung & öffnen")
        precondition(localization.message("运行") == "Ausführen" && localization.label("深色") == "Dunkel")
        precondition(localization.label("取消") == "Cancel" && localization.label("本地诊断…") == "Local Diagnostics…")
        let encoded = try PropertyListEncoder().encode(pack)
        precondition(WindowsLanguagePack.decode(encoded) == pack && WindowsLanguagePack.decode(Data()) == nil)
        let utf16 = try WindowsLanguagePack.parse(sample.data(using: .utf16)!, filename: pack.filename)
        precondition(utf16 == pack)

        for content in [
            "<!DOCTYPE ResourceDictionary SYSTEM \"file:///some-language.dtd\">" + sample,
            sample.replacingOccurrences(of: "<ResourceDictionary ", with: "<ResourceDictionary Source=\"another.xaml\" "),
            root + "<s:String key:Key=\"ConnectButton\"><key:String>Object</key:String></s:String></ResourceDictionary>",
            root + "<s:String key:Key=\"ConnectButton\">First</s:String><s:String key:Key=\"ConnectButton\">Second</s:String></ResourceDictionary>",
            root + "<s:String key:Key=\"WindowsOnly\">No Mac label</s:String></ResourceDictionary>",
            root + "<s:String key:Key=\"ConnectButton\">Unclosed"
        ] {
            do {
                _ = try WindowsLanguagePack.parse(Data(content.utf8), filename: "invalid.xaml")
                preconditionFailure("unsupported dictionary accepted")
            } catch is WindowsLanguageError {}
        }
        do {
            _ = try WindowsLanguagePack.parse(Data(repeating: 0x20, count: 512 * 1024 + 1), filename: "large.xaml")
            preconditionFailure("oversized dictionary accepted")
        } catch WindowsLanguageError.fileTooLarge {}
        print("PASS: Windows XAML localization import, namespaces, entities, UTF-16, fallback, persistence and invalid files")
    }

    private static func catalog(_ language: AppLanguage, in bundle: Bundle) throws -> [String: String] {
        let url = bundle.resourceURL!.appendingPathComponent("\(language.rawValue).lproj/Localizable.strings")
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let labels = plist as? [String: String], !labels.isEmpty else { preconditionFailure("invalid language catalog") }
        return labels
    }
}
