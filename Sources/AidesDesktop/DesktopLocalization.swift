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
        return Locale.preferredLanguages.first?.hasPrefix("zh") == true ? .simplifiedChinese : .english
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
    let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) { self.preferences = preferences }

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
        guard language.resolved == .simplifiedChinese else { return message }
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
    static let interfaceFiles = ["zh-Hans", "Models.zh-Hans", "Chat.zh-Hans", "AreaNavigation.zh-Hans", "Renderer.zh-Hans", "Storage.zh-Hans", "Notion.zh-Hans", "ManualAccounts.zh-Hans", "Decisions.zh-Hans", "ResourceChoices.zh-Hans", "ComponentSignIn.zh-Hans", "DeviceAccess.zh-Hans", "DataAccess.zh-Hans", "AccountSignIn.zh-Hans", "AppleFileRoots.zh-Hans", "AccountRecovery.zh-Hans", "Accounts.zh-Hans", "AppleGateway.zh-Hans", "AppleSources.zh-Hans", "AccountMetadata.zh-Hans", "Reminders.zh-Hans", "AppleDictionary.zh-Hans", "CalendarSource.zh-Hans", "Contacts.zh-Hans", "FileCopy.zh-Hans", "AppleWeather.zh-Hans", "AppleTranslation.zh-Hans", "WeatherPanel.zh-Hans", "FileLocations.zh-Hans", "ContactHandoff.zh-Hans", "GoogleDrivePicker.zh-Hans", "Selection.zh-Hans", "GoogleDriveConsent.zh-Hans", "IWork.zh-Hans", "NotesSource.zh-Hans", "Shortcuts.zh-Hans", "DriveAgentPicker.zh-Hans", "NotesPanel.zh-Hans", "Maps.zh-Hans", "ApplePhotos.zh-Hans", "Plots.zh-Hans", "AppleImpact.zh-Hans", "CalendarReminder.zh-Hans", "GitHubAccount.zh-Hans", "ExternalServiceState.zh-Hans", "GoogleAgentPrivacy.zh-Hans", "AppleMusic.zh-Hans", "MailConsent.zh-Hans", "Cloudflare.zh-Hans", "Vercel.zh-Hans", "ManualConnections.zh-Hans", "MicrosoftAccounts.zh-Hans", "OpenMeteo.zh-Hans"]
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
        // SwiftPM's development bundle and the installed app carry the same resources.
        let packaged = Bundle.main.url(forResource: "Aides_AidesDesktop", withExtension: "bundle").flatMap(Bundle.init(url:))
        let bundle = packaged ?? Bundle.module
        guard let file = bundle.url(forResource: name, withExtension: "json"),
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

    var body: some View {
        Picker(L10n.text("Language"), selection: Binding(
            get: { localization.language },
            set: { localization.language = $0 }
        )) {
            ForEach(AppLanguage.allCases) { language in
                Text(language.label).tag(language)
            }
        }.desktopSelectionControl()
        .accessibilityValue(localization.language.label)
    }
}
