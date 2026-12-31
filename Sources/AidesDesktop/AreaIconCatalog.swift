import AidesCore
import AppKit

enum AreaIconCategory: String, CaseIterable, Identifiable {
    case all = "All", work = "Work", technology = "Technology", learning = "Learning"
    case finance = "Finance", health = "Health", life = "Life", travel = "Travel"
    case creative = "Creative", nature = "Nature", general = "General"

    var id: Self { self }
    var label: String { L10n.lookup(rawValue) }
}

struct AreaIconEntry: Identifiable {
    let id: AreaIcon
    let category: AreaIconCategory

    // Icon identity and recents are independent of the language of its name.
    private var labelKey: String { "areaIcon.name." + id.rawValue }
    private var keywordsKey: String { "areaIcon.keywords." + id.rawValue }
    var label: String { L10n.lookup(labelKey) }

    init(_ symbol: String, _ category: AreaIconCategory) {
        id = AreaIcon(rawValue: symbol)!
        self.category = category
    }

    func matches(_ term: String, languages: [AppLanguage]) -> Bool {
        term.isEmpty || id.rawValue.localizedStandardContains(term) || languages.contains { language in
            L10n.lookup(labelKey, language: language).localizedStandardContains(term) ||
                L10n.lookup(keywordsKey, language: language).localizedStandardContains(term)
        }
    }
}

@MainActor
enum AreaIconCatalog {
    static let available = entries.filter { $0.id.isAvailable }

    static func hasMatch(in category: AreaIconCategory, search: String) -> Bool {
        let term = search.trimmed
        let languages = AppLanguage.allCases
        return available.contains { (category == .all || $0.category == category) && $0.matches(term, languages: languages) }
    }

    static func results(category: AreaIconCategory, search: String, recent: String) -> [AreaIconEntry] {
        let term = search.trimmed
        let languages = AppLanguage.allCases
        let options = available.filter { (category == .all || $0.category == category) && $0.matches(term, languages: languages) }
        let keys = recent.split(separator: ",").prefix(6)
        var seen = Set<AreaIcon>()
        let first = keys.compactMap { key in options.first { $0.id.rawValue == key } }.filter { seen.insert($0.id).inserted }
        return first + options.filter { !seen.contains($0.id) }
    }

    static let recentKey = "aides.recentAreaIcons"

    static func record(_ icon: AreaIcon, defaults: UserDefaults = .standard) {
        var seen = Set([icon.rawValue])
        let previous = (defaults.string(forKey: recentKey) ?? "").split(separator: ",").map(String.init)
        defaults.set(([icon.rawValue] + previous.filter { seen.insert($0).inserted }.prefix(5)).joined(separator: ","),
                     forKey: recentKey)
    }
}

extension AreaIcon {
    fileprivate var isAvailable: Bool {
        NSImage(systemSymbolName: rawValue, accessibilityDescription: nil) != nil
    }

    var displaySymbol: String { isAvailable ? rawValue : fallback.rawValue }
}
