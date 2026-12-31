import Foundation

/// Installed, data-only interface translations. Language tags from a preference,
/// component, or browser are only dictionary keys, never resource paths.
package struct InterfaceLanguageCatalog: Sendable {
    private struct Table: Sendable {
        let name: String
        let messages: [String: ComponentJSON]
        let errors: [String: String]
    }

    private let tables: [String: Table]
    private let fallbacks: [String: [String]]
    package let tags: [String]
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
        var installed = [String: Table]()
        if let root,
           (try? FileManager.default.attributesOfItem(atPath: root.path)[.type]) as? FileAttributeType == .typeDirectory,
           let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil),
           let english = files.first(where: { $0.lastPathComponent == "Language.en.json" }),
           let authority = Self.table(at: english, base: nil) {
            installed["en"] = authority
            for file in files {
                let name = file.lastPathComponent
                guard name.hasPrefix("Language."), name.hasSuffix(".json"), name != "Language.en.json" else { continue }
                let tag = String(name.dropFirst("Language.".count).dropLast(".json".count))
                guard !["und", "mul", "zxx", "system", "root"].contains(tag), ComponentLanguage.canonical(tag) == tag,
                      let table = Self.table(at: file, base: authority) else { continue }
                installed[tag] = table
            }
        }
        tables = installed
        patterns = (installed["en"]?.errors ?? [:]).keys.sorted {
            $0.count == $1.count ? $0 < $1 : $0.count > $1.count
        }.compactMap(Pattern.init)
        tags = ["en"] + installed.keys.filter { $0 != "en" }.sorted()
        fallbacks = Dictionary(uniqueKeysWithValues: tags.map { ($0, ComponentLanguage.order([$0])) })
    }

    package func name(_ tag: String) -> String? { tables[tag]?.name ?? (tag == "en" ? "English" : nil) }

    package func match(_ preferred: [String]) -> String {
        ComponentLanguage.order(preferred).first(where: { tables[$0] != nil }) ?? "en"
    }

    package func text(_ id: String, tag: String) -> String? {
        for candidate in fallbacks[tag] ?? ["en"] {
            if let value = tables[candidate]?.messages[id]?.stringValue { return value }
        }
        return nil
    }

    package func error(_ key: String, tag: String) -> String? {
        for candidate in fallbacks[tag] ?? ["en"] {
            if let value = tables[candidate]?.errors[key] { return value }
        }
        return nil
    }

    package func plural(_ id: String, count: Int, tag: String) -> String? {
        for candidate in fallbacks[tag] ?? ["en"] {
            guard let forms = tables[candidate]?.messages[id]?.objectValue else { continue }
            let category = ComponentLanguage.plural(Double(count), tag: candidate)
            return (forms[category] ?? forms["other"])?.stringValue
        }
        return nil
    }

    private static let categories: Set<String> = ["zero", "one", "two", "few", "many", "other"]
    private static func table(at file: URL, base: Table?) -> Table? {
        guard (try? FileManager.default.attributesOfItem(atPath: file.path)[.type]) as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: file),
              let object = try? ComponentJSONDocument.decode(data, path: file.lastPathComponent, maxDepth: 4).objectValue,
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
