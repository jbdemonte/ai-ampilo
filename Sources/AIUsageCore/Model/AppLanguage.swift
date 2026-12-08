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
    /// Each preference is negotiated the way macOS does it (`pt` → Brazilian Portuguese, `nn` → Bokmål,
    /// `yue-Hant` → Traditional Chinese); English comes after the last preference the app can serve.
    public static func resolve(_ setting: String, preferred: [String] = Locale.preferredLanguages) -> AppLanguage {
        if let explicit = AppLanguage(rawValue: setting) { return explicit }
        let codes = allCases.map(\.rawValue)
        for identifier in preferred {
            guard let first = Bundle.preferredLocalizations(from: codes, forPreferences: [identifier]).first,
                  let match = AppLanguage(rawValue: first) else { continue }
            // The API always returns a candidate and answers English when nothing fits:
            // only take English for a preference that really is English.
            if match == .english && Locale(identifier: identifier).language.languageCode?.identifier != "en" { continue }
            return match
        }
        return .english
    }
}
