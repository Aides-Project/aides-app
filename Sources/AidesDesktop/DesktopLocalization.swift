import AidesCore
import Foundation
import Observation
import SwiftUI

typealias DesktopLanguageCatalog = InterfaceLanguageCatalog

struct AppLanguage: RawRepresentable, CaseIterable, Hashable, Identifiable, Sendable {
    #if DEBUG
    @TaskLocal static var catalog = DesktopLanguageCatalog(root: DesktopResources.root)
    #else
    static let catalog = DesktopLanguageCatalog(root: DesktopResources.root)
    #endif

    static let english = Self(tag: "en")
    static let simplifiedChinese = Self(tag: "zh-Hans")
    static var allCases: [Self] { catalog.tags.map(Self.init(tag:)) }

    let rawValue: String
    private init(tag: String) { rawValue = tag }
    init?(rawValue: String) {
        guard Self.catalog.name(rawValue) != nil else { return nil }
        self.init(tag: rawValue)
    }

    var id: Self { self }
    var label: String { Self.catalog.name(rawValue) ?? rawValue }
    func label(in _: AppLanguage) -> String { label }
    var resolved: Self { self }
    var locale: Locale { Locale(components: Locale.Components(identifier: rawValue)) }
    var layoutDirection: LayoutDirection {
        locale.language.characterDirection == .rightToLeft ? .rightToLeft : .leftToRight
    }

    static func order(_ preferred: [String]) -> [String] { ComponentLanguage.order(preferred) }
    static func match(_ preferred: [String]) -> Self { Self(tag: catalog.match(preferred)) }

    /// Initial setup consults only the primary preference. Subsequent language
    /// changes are explicit choices on this device, independent of macOS.
    static func systemLanguage(from languages: [String]) -> Self {
        match(Array(languages.prefix(1)))
    }
}

extension DesktopAppearance {
    var label: String { label(in: DesktopLocalization.shared.language) }

    func label(in language: AppLanguage) -> String {
        switch self {
        case .system: L10n.lookup("System", language: language)
        case .light: L10n.lookup("Light", language: language)
        case .dark: L10n.lookup("Dark", language: language)
        }
    }
}

@Observable
final class DesktopLocalization: @unchecked Sendable {
    #if DEBUG
    // AppKit can redraw an existing SwiftUI window outside its initiating
    // task. Give that isolated test process a single, fresh defaults suite.
    static let isolatedWindowDomain: String? = ProcessInfo.processInfo.environment["AIDES_LANGUAGE_WINDOWS"] == nil
        ? nil : "Aides.Test.LanguageWindow." + UUID().uuidString
    static var isolatedWindowPreferences: UserDefaults? { isolatedWindowDomain.flatMap { UserDefaults(suiteName: $0) } }
    @TaskLocal static var shared = DesktopLocalization(preferences: isolatedWindowPreferences ?? .standard)
    #else
    static let shared = DesktopLocalization()
    #endif
    private static let preferenceKey = "aides.language"
    private let preferences: UserDefaults
    private let initialLanguage: AppLanguage

    init(preferences: UserDefaults = .standard, systemLanguages: [String] = Locale.preferredLanguages) {
        self.preferences = preferences
        initialLanguage = AppLanguage.systemLanguage(from: systemLanguages)
        guard let stored = preferences.object(forKey: Self.preferenceKey) else { return }
        if stored as? String == "system" {
            preferences.set(initialLanguage.rawValue, forKey: Self.preferenceKey)
        } else if (stored as? String).flatMap(AppLanguage.init(rawValue:)) == nil {
            preferences.set(AppLanguage.english.rawValue, forKey: Self.preferenceKey)
        }
    }

    // Opening the welcome screen or a preview does not commit a preference.
    // The first successful connection samples the system again. Even choosing
    // the preselected row explicitly in setup takes priority over that sample.
    @MainActor func workspaceActivated(systemLanguages: [String] = Locale.preferredLanguages) {
        guard preferences.object(forKey: Self.preferenceKey) == nil else { return }
        language = AppLanguage.systemLanguage(from: systemLanguages)
    }

    // UserDefaults provides thread-safe reads for native panels and background errors.
    var language: AppLanguage {
        get {
            access(keyPath: \.language)
            return preferences.string(forKey: Self.preferenceKey)
                .flatMap(AppLanguage.init(rawValue:)) ?? initialLanguage
        }
        set {
            withMutation(keyPath: \.language) {
                preferences.set(newValue.rawValue, forKey: Self.preferenceKey)
            }
        }
    }
}

enum L10n {
    static var locale: Locale { DesktopLocalization.shared.language.locale }

    static func text(_ message: LocalizedText, id: String? = nil,
                     language: AppLanguage = DesktopLocalization.shared.language) -> String {
        let template = translation(id ?? message.key, language: language) ?? message.key
        return render(template, values: message.values, language: language)
    }

    static func plural(_ id: String, count: Int, values: [String] = [],
                       language: AppLanguage = DesktopLocalization.shared.language) -> String {
        let number = count.formatted(.number.locale(language.locale))
        guard let template = AppLanguage.catalog.plural(id, count: count, tag: language.rawValue) else { return number }
        return render(template, values: [number] + values, language: language)
    }

    static func lookup(_ key: String) -> String {
        lookup(key, language: DesktopLocalization.shared.language)
    }

    static func lookup(_ key: String, language: AppLanguage) -> String {
        translation(key, language: language) ?? key
    }

    private static func translation(_ key: String, language: AppLanguage) -> String? {
        AppLanguage.catalog.text(key, tag: language.rawValue) ?? AppLanguage.catalog.error(key, tag: language.rawValue)
    }

    /// Only whole, known host messages are translatable. A semantic UI ID is
    /// not an error just because a provider happened to send the same text.
    static func error(_ message: String, language: AppLanguage = DesktopLocalization.shared.language) -> String {
        let catalog = AppLanguage.catalog
        if let translated = catalog.error(message, tag: language.rawValue) { return translated }
        if catalog.text(message, tag: "en") == message, let text = catalog.text(message, tag: language.rawValue) { return text }
        let range = NSRange(message.startIndex..., in: message)
        for template in catalog.patterns {
            guard let match = template.pattern.firstMatch(in: message, range: range),
                  let translation = catalog.error(template.key, tag: language.rawValue) else { continue }
            let values = (1..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: message).map { String(message[$0]) } ?? ""
            }
            return render(translation, values: values, language: language)
        }
        return message
    }

    private static let placeholder = try! NSRegularExpression(pattern: #"\[\[([1-9][0-9]*)\]\]"#)

    private static func render(_ template: String, values: [String], language: AppLanguage) -> String {
        guard !values.isEmpty else { return template }
        let bidi = language.layoutDirection == .rightToLeft
        var result = ""
        var past = template.startIndex
        for match in placeholder.matches(in: template, range: NSRange(template.startIndex..., in: template)) {
            guard let placeholderRange = Range(match.range, in: template),
                  let numberRange = Range(match.range(at: 1), in: template),
                  let number = Int(template[numberRange]),
                  values.indices.contains(number - 1) else { continue }
            result += template[past..<placeholderRange.lowerBound]
            let value = values[number - 1]
            result += bidi ? "\u{2068}" + value + "\u{2069}" : value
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
        ), options: Self.options(in: localization.language), allowsReselection: true)
        .accessibilityIdentifier("settings-language")
    }
}
