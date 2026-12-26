import AidesCore
import SwiftUI

extension DesktopLocalization {
    var componentLanguage: String {
        get {
            access(keyPath: \.componentLanguage)
            return preferences.string(forKey: "aides.componentLanguage") ?? "en"
        }
        set {
            withMutation(keyPath: \.componentLanguage) {
                preferences.set(newValue, forKey: "aides.componentLanguage")
            }
        }
    }
}

struct ComponentCopy {
    let tables: [String:ComponentJSON]
    var preferences: [String]?

    static func order(_ preferred: [String]) -> [String] {
        var result = [String]()
        for raw in preferred {
            let tag = raw.replacingOccurrences(of: "_", with: "-")
            let language = Locale.Language(identifier: tag)
            guard let base = language.languageCode?.identifier else { continue }
            var candidates = [tag]
            if let script = language.script?.identifier { candidates.append(base + "-" + script) }
            if base != "zh" || language.script?.identifier != "Hant" { candidates.append(base) }
            for name in candidates where !result.contains(name) { result.append(name) }
        }
        if !result.contains("en") { result.append("en") }
        return result
    }

    static var preferred: [String] { preferred(in: .shared, system: Locale.preferredLanguages) }

    static func preferred(in settings: DesktopLocalization, system: [String]) -> [String] {
        if settings.componentLanguage != "follow" { return [settings.componentLanguage] }
        return settings.language == .system ? system : [settings.language.rawValue]
    }

    static var prefersLegacyChinese: Bool {
        order(preferred).first(where: { ["zh-Hans","en"].contains($0) }) == "zh-Hans"
    }

    static func legacy(_ entries: ComponentJSON?) -> Self {
        let zh = entries?.objectValue ?? [:]
        let en = Dictionary(uniqueKeysWithValues: zh.keys.map { ($0,ComponentJSON.string($0)) })
        return Self(tables: ["en":.object(en),"zh-Hans":.object(zh)])
    }

    var languages: [String] { Self.order(preferences ?? Self.preferred).filter { tables[$0] != nil } }
    /// Built-in form and value labels follow the matched component locale.
    /// Keep their wording independent of user data and package translations.
    var controlLanguage: AppLanguage {
        let language = Locale.Language(identifier: languages.first ?? "en")
        return language.languageCode?.identifier == "zh" && language.script?.identifier == "Hans"
            ? .simplifiedChinese : .english
    }

    var emptySelectionLabel: String { L10n.lookup("None", language: controlLanguage) }

    var direction: LayoutDirection {
        Locale.Language(identifier: languages.first ?? "en").characterDirection == .rightToLeft ? .rightToLeft : .leftToRight
    }

    func message(_ key: String, values: [String:String] = [:], count: Double? = nil) -> String? {
        for language in languages {
            guard let entry = tables[language]?[key] else { continue }
            var text = entry.stringValue
            if let count, entry.objectValue != nil {
                text = (entry[ComponentLanguage.plural(count, tag: language)] ?? entry["other"])?.stringValue
            }
            guard let text else { continue }
            if values.isEmpty { return text }
            return text.replacing(/\{([A-Za-z][A-Za-z0-9_]*)\}/) { values[String($0.1)] ?? "—" }
        }
        return nil
    }

    func resolve(_ text: String, values: [String:String] = [:], count: Double? = nil) -> String {
        guard text.hasPrefix(ComponentMessages.marker) else { return text }
        return message(String(text.dropFirst(ComponentMessages.marker.count)), values: values, count: count) ?? "—"
    }
}

extension ComponentJSON {
    var componentCopy: ComponentCopy { ComponentCopy(tables: self["locales"]?.objectValue ?? [:]) }
    func displayName(_ kind: String, _ entry: ComponentJSON) -> String {
        componentCopy.message(kind + "." + entry.fieldID + ".name") ?? entry.fieldName
    }
}

struct ComponentLanguagePicker: View {
    let workspace: Workspace
    @ViewState private var client: ComponentClient

    init(workspace: Workspace) {
        self.workspace = workspace
        _client = ViewState(initialValue: ComponentClient(workspace: workspace, area: nil))
    }

    private var languages: [String] {
        ChatSession(workspace) == nil ? [] : Self.available(client.installations)
    }

    private var settings: DesktopLocalization { .shared }

    static func available(_ items: [ComponentJSON]) -> [String] {
        Set(items.filter { !$0.flag("invalid") }.flatMap { $0.strings("languages") }).subtracting(["en","follow"]).sorted()
    }

    var body: some View {
        Picker(L10n.text("Component language"), selection: Binding(get: { settings.componentLanguage },
                                                                   set: { settings.componentLanguage = $0 })) {
            Text(verbatim: "English").tag("en")
            Text(L10n.text("Follow Aides")).tag("follow")
            ForEach(languages, id: \.self) { tag in
                Text(verbatim: Locale(identifier: tag).localizedString(forIdentifier: tag) ?? tag).tag(tag)
            }
            if !["en","follow"].contains(settings.componentLanguage), !languages.contains(settings.componentLanguage) {
                Text(verbatim: settings.componentLanguage + " → English").tag(settings.componentLanguage)
            }
        }
        .desktopSelectionControl()
        .componentRefresh(workspace, client: client, languagesOnly: true)
        .onDisappear { client.invalidate() }
    }
}

extension EnvironmentValues {
    @Entry var componentMessages: ComponentCopy? = nil
}
