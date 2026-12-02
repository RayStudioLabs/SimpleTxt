import Foundation

enum InterfaceLanguage: String, CaseIterable {
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"
    case german = "de"
    case french = "fr"
    case spanish = "es"
    case japanese = "ja"
    case korean = "ko"
    case brazilianPortuguese = "pt-BR"
    case italian = "it"

    static let system = "system"

    var name: String {
        switch self {
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .english: "English"
        case .german: "Deutsch"
        case .french: "Français"
        case .spanish: "Español"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .brazilianPortuguese: "Português (Brasil)"
        case .italian: "Italiano"
        }
    }

    static func resolve(_ preference: String, systemLanguages: [String] = Locale.preferredLanguages) -> Self {
        if let chosen = Self(rawValue: preference) { return chosen }
        for identifier in systemLanguages {
            let parts = identifier.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" })
            guard let base = parts.first else { continue }
            if base == "zh" {
                if parts.contains("hant") { return .traditionalChinese }
                if parts.contains("hans") { return .simplifiedChinese }
                return parts.contains(where: { ["tw", "hk", "mo"].contains($0) })
                    ? .traditionalChinese : .simplifiedChinese
            }
            if base == "pt" { return .brazilianPortuguese }
            if let language = Self(rawValue: String(base)) { return language }
        }
        return .english
    }

    private static let bundles: [Self: Bundle] = Dictionary(uniqueKeysWithValues: allCases.compactMap { language in
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("\(language.rawValue).lproj"),
              let bundle = Bundle(url: url) else { return nil }
        return (language, bundle)
    })

    func text(_ key: String, _ arguments: CVarArg...) -> String {
        let localized = Self.bundles[self]?.localizedString(forKey: key, value: nil, table: nil)
        let format = localized.flatMap { $0 == key ? nil : $0 }
            ?? Self.bundles[.english]?.localizedString(forKey: key, value: nil, table: nil)
            ?? key
        return arguments.isEmpty ? format : String(format: format, arguments: arguments)
    }

    func describe(_ error: Error) -> String {
        if let documentError = error as? DocumentError { return text(documentError.messageKey) }
        return error.localizedDescription
    }
}
