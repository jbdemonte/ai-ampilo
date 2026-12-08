import Foundation

public enum AppLanguage: String, CaseIterable, Sendable {
    // Display order of the language picker.
    case english = "en", french = "fr", spanish = "es", portuguesePortugal = "pt-PT", portuguese = "pt-BR"
    case german = "de", italian = "it", polish = "pl", dutch = "nl", turkish = "tr", indonesian = "id"
    case czech = "cs", romanian = "ro", hungarian = "hu", swedish = "sv", danish = "da", norwegianBokmal = "nb"
    case finnish = "fi", japanese = "ja", korean = "ko", simplifiedChinese = "zh-Hans", traditionalChinese = "zh-Hant"
    case russian = "ru", thai = "th", ukrainian = "uk", greek = "el", vietnamese = "vi"

    /// Value of `Settings.language` meaning "follow macOS".
    public static let systemSetting = "system"

    public var nativeName: String {
        switch self {
        case .english: "English"
        case .french: "Français"
        case .spanish: "Español"
        case .portuguesePortugal: "Português"
        case .portuguese: "Português (Brasil)"
        case .german: "Deutsch"
        case .italian: "Italiano"
        case .polish: "Polski"
        case .dutch: "Nederlands"
        case .turkish: "Türkçe"
        case .indonesian: "Bahasa Indonesia"
        case .czech: "Čeština"
        case .romanian: "Română"
        case .hungarian: "Magyar"
        case .swedish: "Svenska"
        case .danish: "Dansk"
        case .norwegianBokmal: "Norsk bokmål"
        case .finnish: "Suomi"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .russian: "Русский"
        case .thai: "ไทย"
        case .ukrainian: "Українська"
        case .greek: "Ελληνικά"
        case .vietnamese: "Tiếng Việt"
        }
    }

    /// An explicit setting wins; "system", an empty or an unknown value follow the macOS language order.
    /// Falls back to English when macOS uses none of the app's languages.
    public static func resolve(_ setting: String, preferred: [String] = Locale.preferredLanguages) -> AppLanguage {
        if let explicit = AppLanguage(rawValue: setting) { return explicit }
        for identifier in preferred {
            if let match = match(identifier) { return match }
        }
        return .english
    }

    private static func match(_ identifier: String) -> AppLanguage? {
        let locale = Locale(identifier: identifier)
        guard let code = locale.language.languageCode?.identifier else { return nil }
        let script = locale.language.script?.identifier, region = locale.language.region?.identifier
        switch code {
        case "pt": return region == "BR" ? .portuguese : .portuguesePortugal
        case "zh":
            if let script { return script == "Hant" ? .traditionalChinese : .simplifiedChinese }
            return ["TW", "HK", "MO"].contains(region ?? "") ? .traditionalChinese : .simplifiedChinese
        case "no", "nb": return .norwegianBokmal
        case "in": return .indonesian
        default: return AppLanguage(rawValue: code)
        }
    }
}
