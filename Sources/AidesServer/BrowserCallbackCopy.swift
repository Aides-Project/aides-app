import AidesCore
import Foundation

/// Only legacy browser callbacks rendered by the server use the browser's
/// preference. Never reflect the request, provider text or authorization data.
struct BrowserCallbackCopy: Sendable {
    enum Result: String, CaseIterable {
        case connected = "oauth.chatgpt.connected"
        case retry = "oauth.chatgpt.retry"
        case accepted = "oauth.loopback.continue"
        case invalid = "oauth.loopback.invalid"

        var fallback: String {
            switch self {
            case .connected: "ChatGPT is connected. You can return to Aides."
            case .retry: "ChatGPT could not connect. Return to Aides and start sign-in again."
            case .accepted: "Return to Aides to continue."
            case .invalid: "Invalid callback."
            }
        }
    }

    // The installed helper shares the desktop bundle. A standalone server
    // uses the English fallback and never searches its working directory.
    static func resources(for executable: URL?) -> URL? {
        guard let executable, executable.lastPathComponent == "AidesServer" else { return nil }
        let helpers = executable.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        let resources = contents.appending(component: "Resources")
        guard helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents", app.pathExtension == "app",
              [app, contents, helpers, resources].allSatisfy({
                  (try? FileManager.default.attributesOfItem(atPath: $0.path)[.type]) as? FileAttributeType == .typeDirectory
              }) else { return nil }
        return InterfaceLanguageCatalog.resources(in: resources.appending(component: "Aides_AidesDesktop.bundle"))
    }

    // Do not read or parse files on the HTTP event loop. Retain just the four
    // known responses per language, not a second desktop catalog.
    static let installed = Task.detached {
        BrowserCallbackCopy(catalog: InterfaceLanguageCatalog(root: resources(for: Bundle.main.executableURL)))
    }

    private let translations: [String: [Result: String]]

    init(catalog: InterfaceLanguageCatalog) {
        translations = Dictionary(uniqueKeysWithValues: catalog.tags.map { tag in
            (tag, Dictionary(uniqueKeysWithValues: Result.allCases.map {
                ($0, catalog.text($0.rawValue, tag: tag) ?? $0.fallback)
            }))
        })
    }

    func text(_ result: Result, acceptLanguage: String?) -> String {
        guard let header = acceptLanguage, header.utf8.count <= 512 else {
            return translations["en"]?[result] ?? result.fallback
        }
        var primary = "en"
        var priority = 0.0
        for item in header.split(separator: ",") {
            let parts = item.split(separator: ";", omittingEmptySubsequences: false)
            guard let first = parts.first, parts.count <= 2 else { continue }
            var weight = 1.0
            if parts.count == 2 {
                let quality = parts[1].trimmingCharacters(in: .whitespaces).lowercased()
                guard quality.hasPrefix("q="), let value = Double(quality.dropFirst(2)), (0...1).contains(value) else { continue }
                weight = value
            }
            if weight > priority {
                priority = weight
                primary = first.trimmingCharacters(in: .whitespaces)
            }
        }
        for tag in ComponentLanguage.order([primary]) {
            if let value = translations[tag]?[result] { return value }
        }
        return result.fallback
    }
}
