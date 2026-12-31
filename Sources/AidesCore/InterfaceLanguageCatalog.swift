import Foundation
import Synchronization

/// Installed, data-only interface translations. Language tags from a preference,
/// component, or browser are only dictionary keys, never resource paths.
package final class InterfaceLanguageCatalog: Sendable {
    private struct Table: Sendable {
        let name: String
        let messages: [String: ComponentJSON]
        let errors: [String: String]
    }

    /// Snapshot regular files at discovery. Decode an additional language only
    /// on first use, with the same validation for menu discovery and lookup.
    /// Distinct languages can load concurrently, and failed decodes are cached.
    private final class Translation: Sendable {
        private enum State { case pending(Data, String), loaded(Table?) }
        private let state: Mutex<State>

        init(data: Data, name: String) { state = Mutex(.pending(data, name)) }

        func load(base: Table) -> Table? {
            state.withLock { current in
                switch current {
                case .loaded(let value):
                    return value
                case .pending(let bytes, let name):
                    let value = table(bytes, name: name, base: base)
                    current = .loaded(value)
                    return value
                }
            }
        }
    }

    private let english: Table?
    private let translations: [String: Translation]
    private let fallbacks: [String: [String]]
    // Enumeration (the picker and multilingual search) needs every native
    // name. Validate independent files in parallel once, then reuse that list.
    private let available = Mutex<[String]?>(nil)
    package var tags: [String] {
        available.withLock { cached in
            if let cached { return cached }
            let candidates = Array(translations.keys)
            DispatchQueue.concurrentPerform(iterations: candidates.count) { index in
                _ = self.table(for: candidates[index])
            }
            let names = ["en"] + candidates.filter { table(for: $0) != nil }.sorted()
            cached = names
            return names
        }
    }

    private func table(for tag: String) -> Table? {
        guard let english else { return nil }
        return tag == "en" ? english : translations[tag]?.load(base: english)
    }

    package struct Pattern: Sendable {
        package let key: String
        package let pattern: NSRegularExpression

        init?(_ key: String) {
            let parts = key.matches(of: /\[\[([1-9][0-9]*)\]\]/)
            guard !parts.isEmpty else { return nil }
            var source = "\\A"
            var past = key.startIndex
            for (index, match) in parts.enumerated() {
                guard Int(match.1) == index + 1 else { return nil }
                source += NSRegularExpression.escapedPattern(for: String(key[past..<match.range.lowerBound])) + "(.+?)"
                past = match.range.upperBound
            }
            source += NSRegularExpression.escapedPattern(for: String(key[past...])) + "\\z"
            guard let pattern = try? NSRegularExpression(pattern: source, options: [.dotMatchesLineSeparators]) else { return nil }
            self.key = key
            self.pattern = pattern
        }
    }
    package let patterns: [Pattern]

    package static func resources(in bundle: URL) -> URL? {
        func directory(_ url: URL) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType == .typeDirectory
        }
        guard directory(bundle) else { return nil }
        let contents = bundle.appending(component: "Contents")
        if (try? FileManager.default.attributesOfItem(atPath: contents.path)) == nil { return bundle }
        let resources = contents.appending(component: "Resources")
        return directory(contents) && directory(resources) ? resources : nil
    }

    package init(root: URL?) {
        var installed = [String: Translation]()
        var base: Table?
        if let root,
           (try? FileManager.default.attributesOfItem(atPath: root.path)[.type]) as? FileAttributeType == .typeDirectory,
           let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil),
           let source = files.first(where: { $0.lastPathComponent == "Language.en.json" }),
           let bytes = Self.read(source), let authority = Self.table(bytes, name: source.lastPathComponent, base: nil) {
            base = authority
            for file in files {
                let name = file.lastPathComponent
                guard name.hasPrefix("Language."), name.hasSuffix(".json"), name != "Language.en.json" else { continue }
                let tag = String(name.dropFirst("Language.".count).dropLast(".json".count))
                guard !["und", "mul", "zxx", "system", "root"].contains(tag), ComponentLanguage.canonical(tag) == tag,
                      let data = Self.read(file) else { continue }
                installed[tag] = Translation(data: data, name: name)
            }
        }
        english = base
        translations = installed
        patterns = (base?.errors ?? [:]).keys.sorted {
            $0.count == $1.count ? $0 < $1 : $0.count > $1.count
        }.compactMap(Pattern.init)
        fallbacks = Dictionary(uniqueKeysWithValues: (["en"] + installed.keys).map { ($0, ComponentLanguage.order([$0])) })
    }

    package func name(_ tag: String) -> String? { table(for: tag)?.name ?? (tag == "en" ? "English" : nil) }

    package func match(_ preferred: [String]) -> String {
        ComponentLanguage.order(preferred).first(where: { table(for: $0) != nil }) ?? "en"
    }

    package func text(_ id: String, tag: String) -> String? {
        for candidate in fallbacks[tag] ?? ["en"] {
            if let value = table(for: candidate)?.messages[id]?.stringValue { return value }
        }
        return nil
    }

    package func error(_ key: String, tag: String) -> String? {
        for candidate in fallbacks[tag] ?? ["en"] {
            if let value = table(for: candidate)?.errors[key] { return value }
        }
        return nil
    }

    package func plural(_ id: String, count: Int, tag: String) -> String? {
        for candidate in fallbacks[tag] ?? ["en"] {
            guard let forms = table(for: candidate)?.messages[id]?.objectValue else { continue }
            let category = ComponentLanguage.plural(Double(count), tag: candidate)
            return (forms[category] ?? forms["other"])?.stringValue
        }
        return nil
    }

    private static let categories: Set<String> = ["zero", "one", "two", "few", "many", "other"]
    private static func read(_ file: URL) -> Data? {
        guard (try? FileManager.default.attributesOfItem(atPath: file.path)[.type]) as? FileAttributeType == .typeRegular else { return nil }
        return try? Data(contentsOf: file)
    }

    private static func table(_ data: Data, name filename: String, base: Table?) -> Table? {
        guard let object = try? ComponentJSONDocument.decode(data, path: filename, maxDepth: 4).objectValue,
              Set(object.keys) == ["name", "messages", "errors"],
              let name = object["name"]?.stringValue, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              let messages = object["messages"]?.objectValue, let errors = object["errors"]?.objectValue,
              Set(messages.keys).isDisjoint(with: errors.keys) else { return nil }
        var valid = [String: ComponentJSON]()
        for (id, value) in messages where !id.isEmpty {
            let original = base?.messages[id]
            if let text = value.stringValue {
                guard base == nil || original?.stringValue != nil,
                      compatible(text, with: original?.stringValue) else { continue }
            } else {
                guard let forms = value.objectValue, let other = forms["other"]?.stringValue,
                      other.contains("[[1]]"), categories.isSuperset(of: forms.keys),
                      base == nil || original?["other"]?.stringValue != nil,
                      forms.values.allSatisfy({ compatible($0.stringValue, with: original?["other"]?.stringValue ?? other) })
                else { continue }
            }
            valid[id] = value
        }
        var validErrors = [String: String]()
        for (key, value) in errors where !key.isEmpty {
            guard base == nil || base?.errors[key] != nil, let text = value.stringValue,
                  compatible(text, with: key) else { continue }
            validErrors[key] = text
        }
        return Table(name: name, messages: valid, errors: validErrors)
    }

    // Missing entries, malformed translations and changed parameters each fall
    // through independently. Reordering is allowed, losing a value is not.
    private static func compatible(_ text: String?, with source: String?) -> Bool {
        guard let text, !text.isEmpty,
              text.utf8.allSatisfy({ $0 >= 32 || $0 == 9 || $0 == 10 || $0 == 13 }),
              text.contains(where: { !$0.isWhitespace }) else { return false }
        guard text.contains("[[") || text.contains("]]") || source?.contains("[[") == true else { return true }
        func slots(_ value: String) -> [String]? {
            let indices = value.matches(of: /\[\[([1-9][0-9]*)\]\]/).map { String($0.1) }
            let names = Set(indices)
            guard indices.count == value.ranges(of: "[[").count, indices.count == value.ranges(of: "]]").count,
                  names == Set((0..<names.count).map { String($0 + 1) }) else { return nil }
            return indices.sorted()
        }
        guard let parameters = slots(text) else { return false }
        return source.map { slots($0) == parameters } ?? true
    }
}
