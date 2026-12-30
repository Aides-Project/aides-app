import Foundation
import Observation
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable {
    case system, english = "en", simplifiedChinese = "zh-Hans"

    var id: Self { self }

    var label: String { label(in: DesktopLocalization.shared.language) }

    func label(in language: AppLanguage) -> String {
        switch self {
        case .system: L10n.systemOption(in: language)
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        }
    }

    var resolved: Self {
        guard self == .system else { return self }
        return Self.systemLanguage(from: Locale.preferredLanguages)
    }

    /// Keep the app's primary-language policy. Other system preferences are
    /// not additional fallback languages for installed components.
    static func systemLanguage(from languages: [String]) -> Self {
        guard let first = languages.first else { return .english }
        let preferred = Locale.Language(identifier: first)
        return preferred.languageCode?.identifier == "zh" && preferred.script?.identifier != "Hant"
            ? .simplifiedChinese : .english
    }
}

extension DesktopAppearance {
    var label: String { label(in: DesktopLocalization.shared.language) }

    func label(in language: AppLanguage) -> String {
        switch self {
        case .system: L10n.systemOption(in: language)
        case .light: L10n.lookup("Light", language: language)
        case .dark: L10n.lookup("Dark", language: language)
        }
    }
}

@Observable
final class DesktopLocalization: @unchecked Sendable {
    #if DEBUG
    @TaskLocal static var shared = DesktopLocalization()
    #else
    static let shared = DesktopLocalization()
    #endif
    private static let preferenceKey = "aides.language"
    private let preferences: UserDefaults
    private let notifications: NotificationCenter
    @ObservationIgnored private var localeObserver: NSObjectProtocol?

    init(preferences: UserDefaults = .standard, notifications: NotificationCenter = .default) {
        self.preferences = preferences
        self.notifications = notifications
        localeObserver = notifications.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.language == .system else { return }
            // Re-resolve in every open window without replacing any view or
            // writing a concrete language back over the System preference.
            self.withMutation(keyPath: \.language) {}
        }
    }

    deinit {
        if let localeObserver { notifications.removeObserver(localeObserver) }
    }

    // UserDefaults provides thread-safe reads for native panels and background errors.
    var language: AppLanguage {
        get {
            access(keyPath: \.language)
            return preferences.string(forKey: Self.preferenceKey)
                .flatMap(AppLanguage.init(rawValue:)) ?? .system
        }
        set {
            withMutation(keyPath: \.language) {
                preferences.set(newValue.rawValue, forKey: Self.preferenceKey)
            }
        }
    }
}

enum L10n {
    fileprivate static func systemOption(in language: AppLanguage) -> String {
        lookup("System", language: language)
    }

    static var locale: Locale {
        let language = DesktopLocalization.shared.language
        return language == .system ? .autoupdatingCurrent : Locale(identifier: language.rawValue)
    }

    static func text(_ message: LocalizedText) -> String {
        render(lookup(message.key), values: message.values)
    }

    static func lookup(_ key: String) -> String {
        lookup(key, language: DesktopLocalization.shared.language)
    }

    static func lookup(_ key: String, language: AppLanguage) -> String {
        guard language.resolved == .simplifiedChinese else { return key }
        return translation(for: key) ?? key
    }

    private static func translation(for key: String) -> String? {
        interface[key] ?? chineseErrors[key]
    }

    /// Translates app-defined errors from current and older servers. Unrecognized
    /// provider messages and other data remain available in their original form.
    static func error(_ message: String, language: AppLanguage = DesktopLocalization.shared.language) -> String {
        guard language.resolved == .simplifiedChinese else {
            // These older host errors refer to controls that now use explicit choices.
            switch message {
            case "Nothing was sent to the cloud. Specify which turns to exclude, or remove previous sources and use only this message.":
                return "Nothing was sent to the cloud. The host couldn’t verify the chat range. Select the exchanges again or turn on “This message only”."
            case "Remove the prior source or clarify which material to use.":
                return "Remove the previous source or select the material again."
            default: return message
            }
        }
        if let translated = translation(for: message) { return translated }
        let range = NSRange(message.startIndex..., in: message)
        for template in errorTemplates {
            guard let match = template.pattern.firstMatch(in: message, range: range) else { continue }
            let values = (1..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: message).map { String(message[$0]) } ?? ""
            }
            return render(template.translation, values: values)
        }
        return message
    }

    private static let placeholder = try! NSRegularExpression(pattern: #"\[\[([1-9][0-9]*)\]\]"#)

    // Discover and load tables from the same desktop resource root. Keep the base
    // table first and server error templates separate from UI translations.
    static let interfaceFiles: [String] = {
        guard let root = DesktopResources.root,
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return ["zh-Hans"] }
        return ["zh-Hans"] + names
            .filter { $0.hasSuffix(".zh-Hans.json") && $0 != "Errors.zh-Hans.json" }
            .sorted()
            .map { String($0.dropLast(".json".count)) }
    }()

    private static let interface = interfaceFiles.reduce(into: [String: String]()) { result, file in
        result.merge(load(file)) { first, _ in first }
    }
    private static let chineseErrors = load("Errors.zh-Hans")
    private static let errorTemplates: [ErrorTemplate] = chineseErrors.keys.sorted {
        $0.count == $1.count ? $0 < $1 : $0.count > $1.count
    }.compactMap { key in
        let parts = placeholder.matches(in: key, range: NSRange(key.startIndex..., in: key))
        guard !parts.isEmpty, let translation = chineseErrors[key] else { return nil }
        var source = "\\A"
        var past = key.startIndex
        for match in parts {
            guard let range = Range(match.range, in: key) else { return nil }
            source += NSRegularExpression.escapedPattern(for: String(key[past..<range.lowerBound])) + "(.+?)"
            past = range.upperBound
        }
        source += NSRegularExpression.escapedPattern(for: String(key[past...])) + "\\z"
        guard let pattern = try? NSRegularExpression(pattern: source, options: [.dotMatchesLineSeparators]) else {
            return nil
        }
        return ErrorTemplate(pattern: pattern, translation: translation)
    }

    private struct ErrorTemplate {
        let pattern: NSRegularExpression
        let translation: String
    }

    private static func load(_ name: String) -> [String: String] {
        guard let file = DesktopResources.root?.appending(component: name + ".json"),
              (try? FileManager.default.attributesOfItem(atPath: file.path)[.type]) as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private static func render(_ template: String, values: [String]) -> String {
        guard !values.isEmpty else { return template }
        var result = ""
        var past = template.startIndex
        for match in placeholder.matches(in: template, range: NSRange(template.startIndex..., in: template)) {
            guard let placeholderRange = Range(match.range, in: template),
                  let numberRange = Range(match.range(at: 1), in: template),
                  let number = Int(template[numberRange]),
                  values.indices.contains(number - 1) else { continue }
            result += template[past..<placeholderRange.lowerBound]
            result += values[number - 1]
            past = placeholderRange.upperBound
        }
        return result + template[past...]
    }
}

struct LocalizedText: ExpressibleByStringInterpolation {
    let key: String
    let values: [String]

    init(stringLiteral value: String) {
        key = value
        values = []
    }

    init(stringInterpolation: StringInterpolation) {
        key = stringInterpolation.key
        values = stringInterpolation.values
    }

    struct StringInterpolation: StringInterpolationProtocol {
        private(set) var key = ""
        private(set) var values: [String] = []

        init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity)
            values.reserveCapacity(interpolationCount)
        }

        mutating func appendLiteral(_ literal: String) { key += literal }

        mutating func appendInterpolation<T>(_ value: T) {
            values.append(String(describing: value))
            key += "[[\(values.count)]]"
        }
    }
}

struct LanguagePicker: View {
    private let localization = DesktopLocalization.shared

    static func options(in language: AppLanguage) -> [DesktopOption<AppLanguage>] {
        AppLanguage.allCases.map { DesktopOption($0, $0.label(in: language)) }
    }

    var body: some View {
        DesktopPicker(L10n.lookup("Language", language: localization.language), selection: Binding(
            get: { localization.language },
            set: { localization.language = $0 }
        ), options: Self.options(in: localization.language))
        .accessibilityIdentifier("settings-language")
    }
}
