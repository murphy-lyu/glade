import Foundation

enum GladeLanguage: String, CaseIterable {
    case system, chinese = "zh-Hans", english = "en"

    static let key = "interfaceLanguage"

    var title: String {
        switch self {
        case .system: return L("跟随系统")
        case .chinese: return "简体中文"
        case .english: return "English"
        }
    }

    static var selected: Self {
        UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .system
    }

    static var effective: Self {
        if selected != .system { return selected }
        let preferred = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en"
        return preferred.hasPrefix("zh") ? .chinese : .english
    }

    fileprivate static let englishBundle = Bundle.main.url(forResource: "en", withExtension: "lproj").flatMap(Bundle.init(url:))
}

func L(_ source: String, _ arguments: CVarArg...) -> String {
    let text = GladeLanguage.effective == .english
        ? GladeLanguage.englishBundle?.localizedString(forKey: source, value: source, table: nil) ?? source : source
    return arguments.isEmpty ? text : String(format: text, locale: Locale.current, arguments: arguments)
}

func projectCheckDate(_ date: Date) -> String {
    let locale = Locale(identifier: GladeLanguage.effective == .chinese ? "zh_CN" : "en_US")
    return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
}
