import Foundation

package enum ComponentPackagePath {
    package static func valid(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return path.utf8.count <= 240 && parts.count <= 7 && parts.allSatisfy {
            !$0.hasSuffix(".") && $0.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]*/) != nil
        }
    }
}

/// One root per package. Never probe an alternate location for missing entries
/// or scripts. Keep the original names and bytes for hashing and execution.
package struct ComponentConnectorPaths {
    package enum Root: String {
        case legacy = "connector", current = "connectors"

        package init?(entry: String) {
            guard ComponentPackagePath.valid(entry), entry.hasSuffix(".json"), !entry.contains(".."),
                  let delimiter = entry.firstIndex(of: "/") else { return nil }
            self.init(rawValue: String(entry[..<delimiter]))
        }

        package var scripts: String { rawValue + "/scripts/" }
    }

    package let root: Root?
    package let definitions: [String: ComponentJSON]
    package let scripts: Set<String>

    package init(manifest: ComponentJSON, files: [String: Data]) throws {
        var selected: Root?
        var names = Set<String>()
        var definitions = [String: ComponentJSON]()
        var scripts = Set<String>()
        let entries = manifest["connectors"]?.arrayValue ?? []
        for (i, entry) in entries.enumerated() {
            let field = "component.json#/connectors/\(i)/entry"
            let path = entry["entry"]?.stringValue ?? ""
            guard let candidate = Root(entry: path), selected == nil || selected == candidate else {
                throw StorageError("path: \(field) (\(path))")
            }
            if selected == nil, candidate == .current {
                guard let minimum = manifest["minAidesVersion"]?.stringValue,
                      try !ComponentVersion.precedes(minimum, HostCapability.widgetsAndConnectorsMinimum)
                else { throw StorageError("version: component.json#/minAidesVersion (\(path))") }
            }
            selected = candidate
            guard names.insert(path.lowercased()).inserted else { throw StorageError("duplicate: \(field) (\(path))") }
            guard let data = files[path] else { throw StorageError("missing: \(field) (\(path))") }
            let body = try ComponentJSONDocument.decode(data, path: path)
            definitions[path] = body
            for (j, op) in (body["operations"]?.arrayValue ?? []).enumerated() {
                guard let execution = op["execution"] else { continue }
                let javascript = execution["adapter"] == .string("javascript")
                guard javascript || execution["script"] != nil else { continue }
                let location = "\(path)#/operations/\(j)/execution/script"
                let script = execution["script"]?.stringValue ?? ""
                guard javascript, script.hasPrefix(candidate.scripts), script.hasSuffix(".js"),
                      ComponentPackagePath.valid(script) else { throw StorageError("path: \(location) (\(script))") }
                // Distinct operations and connectors may share the exact same script.
                guard scripts.insert(script).inserted else { continue }
                guard names.insert(script.lowercased()).inserted else { throw StorageError("duplicate: \(location) (\(script))") }
                guard let bytes = files[script] else { throw StorageError("missing: \(location) (\(script))") }
                guard let source = String(data: bytes, encoding: .utf8),
                      !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw StorageError("string: " + script) }
            }
        }
        for name in files.keys.sorted() {
            guard let first = name.split(separator: "/").first, Root(rawValue: first.lowercased()) != nil else { continue }
            guard definitions[name] != nil || scripts.contains(name) else { throw StorageError("undeclared: " + name) }
        }
        self.root = selected
        self.definitions = definitions
        self.scripts = scripts
    }
}
