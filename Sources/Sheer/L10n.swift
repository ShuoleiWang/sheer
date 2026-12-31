import SwiftUI

/// Languages the app ships, one folder each in Localization/. To add one, see CONTRIBUTING.md.
enum Language: String, CaseIterable {
    case english = "en", arabic = "ar", german = "de", spanish = "es", french = "fr", italian = "it", japanese = "ja",
         korean = "ko", portuguese = "pt-BR", russian = "ru", simplifiedChinese = "zh-Hans", traditionalChinese = "zh-Hant"

    /// Each language in its own words, so people can find theirs.
    var name: String {
        switch self {
        case .english: "English"
        case .arabic: "العربية"
        case .german: "Deutsch"
        case .spanish: "Español"
        case .french: "Français"
        case .italian: "Italiano"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .portuguese: "Português (Brasil)"
        case .russian: "Русский"
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        }
    }

    var isRightToLeft: Bool { self == .arabic }

    /// The best match for the languages set in macOS.
    static var system: Language {
        Bundle.preferredLocalizations(from: allCases.map(\.rawValue), forPreferences: Locale.preferredLanguages)
            .first.flatMap(Language.init) ?? .english
    }
}

/// The language can change while the app runs, so strings are looked up here and not left to the system.
/// Keys are the English text; a missing translation falls back to it.
enum L10n {
    private(set) static var current = Language.english
    /// What the viewer picked; nil follows the system.
    private(set) static var choice: Language?
    private static var table: [String: String] = [:]

    static var locale: Locale { Locale(identifier: current.rawValue) }

    static func use(_ language: Language?) {
        choice = language
        current = language ?? .system
        table = [:]
        // In the app the tables are resources; a bare `swift build` binary finds them in the source tree.
        let roots = [Bundle.main.resourceURL, URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Localization")]
        for root in roots.compactMap({ $0 }) {
            let file = root.appendingPathComponent("\(current.rawValue).lproj/Localizable.strings")
            if let found = NSDictionary(contentsOf: file) as? [String: String] {
                table = found
                return
            }
        }
    }

    static func string(_ key: String) -> String { table[key] ?? key }
}

/// The text for `key` (its English wording) in the app's language, with `args` filled in.
func L(_ key: String, _ args: CVarArg...) -> String {
    let text = L10n.string(key)
    return args.isEmpty && !text.contains("%%") ? text : String(format: text, arguments: args)
}

extension View {
    /// For text that should read in the language's own direction. The controls around it stay as they are:
    /// a play button and a timeline point forwards in time in every language.
    func readingDirection() -> some View {
        environment(\.layoutDirection, L10n.current.isRightToLeft ? .rightToLeft : .leftToRight)
    }
}
