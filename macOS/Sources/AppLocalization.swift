import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"

    static let preferenceKey = "appLanguage"
    static let active = UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .simplifiedChinese

    var id: Self { self }
    var locale: Locale { Locale(identifier: rawValue) }

    var name: String {
        switch self {
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁體中文"
        case .english: return "English"
        }
    }
}

struct LocalizedMessage: ExpressibleByStringInterpolation {
    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var key = ""
        fileprivate var arguments: [String] = []

        init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity)
            arguments.reserveCapacity(interpolationCount)
        }

        mutating func appendLiteral(_ literal: String) { key += literal }

        mutating func appendInterpolation<Value>(_ value: Value) {
            arguments.append(String(describing: value))
            key += "{\(arguments.count)}"
        }
    }

    fileprivate let key: String
    fileprivate let arguments: [String]

    init(stringLiteral value: String) {
        key = value
        arguments = []
    }

    init(stringInterpolation: StringInterpolation) {
        key = stringInterpolation.key
        arguments = stringInterpolation.arguments
    }
}

struct AppLocalization {
    static let active = Self(language: AppLanguage.active, overrides: WindowsLanguagePack.active?.labels ?? [:])
    private static let placeholder = try! NSRegularExpression(pattern: #"\{([1-9][0-9]*)\}"#)
    private let bundle: Bundle?
    private let overrides: [String: String]

    init(language: AppLanguage, resources: Bundle = .main, overrides: [String: String] = [:]) {
        bundle = resources.url(forResource: language.rawValue, withExtension: "lproj").flatMap(Bundle.init(url:))
        self.overrides = overrides
    }

    func label(_ key: String) -> String {
        overrides[key] ?? bundle?.localizedString(forKey: key, value: key, table: "Localizable") ?? key
    }

    func message(_ message: LocalizedMessage) -> String {
        let template = label(message.key)
        guard !message.arguments.isEmpty else { return template }
        let matches = Self.placeholder.matches(in: template, range: NSRange(template.startIndex..., in: template))
        var result = ""
        var cursor = template.startIndex
        for match in matches {
            guard let token = Range(match.range, in: template), let indexRange = Range(match.range(at: 1), in: template),
                  let ordinal = Int(template[indexRange]), message.arguments.indices.contains(ordinal - 1) else { continue }
            result += template[cursor..<token.lowerBound]
            result += message.arguments[ordinal - 1]
            cursor = token.upperBound
        }
        result += template[cursor...]
        return result
    }
}

func tr(_ message: LocalizedMessage) -> String { AppLocalization.active.message(message) }

func localizedLabel(_ key: String) -> String { AppLocalization.active.label(key) }
