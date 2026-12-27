import AidesCore
import Foundation

extension OperationGateway {
    /// Called after PackageContract validated every entry and message table,
    /// inside the installation transaction. Keep the allowlist deliberately
    /// small. Even a UI definition can change which operation a button invokes.
    func automaticReplacementAllowed(_ item: InstalledComponent, batch: LocalImport, in state: ServerState) -> Bool {
        guard item.effectiveUpdatePolicy == "auto",
              state.installed?[item.storageKey]?.effectiveUpdatePolicy == "auto" else { return false }
        return presentationReplacement(item, batch: batch, in: state)
    }

    /// The user's delivery policy determines who may initiate an update. The
    /// same content checks determine which grants may survive either route.
    func presentationReplacement(_ item: InstalledComponent, batch: LocalImport, in state: ServerState) -> Bool {
        guard let source = item.github, source.official,
              item.installation != nil, let generation = item.generation,
              let active = state.installed?[item.storageKey], active.generation == generation,
              source.digest == item.digest,
              source.version == item.manifest.version, item.definitions != nil else { return false }
        do {
            // Read and verify every original file at its recorded path. A damaged
            // installation must not acquire a new generation with old grants.
            var original = [String:Data]()
            for path in item.hashes.keys {
                try Task.checkCancellation()
                original[path] = try ComponentRead.entry(item, path: path, registry: registry)
            }
            return try PresentationUpdate.matches(original, batch.files, version: source.version)
        } catch {
            return false
        }
    }
}

/// This comparison never rewrites the installed, staged, or signed package.
/// Only the root of declared connector paths and the two static widget fields
/// may differ in addition to the existing version and translations allowance.
private enum PresentationUpdate {
    typealias Root = ComponentConnectorPaths.Root

    static func matches(_ old: [String:Data], _ new: [String:Data], version: String) throws -> Bool {
        guard let before = old["component.json"], let after = new["component.json"] else { return false }
        let original = try PackageJSON.decode(before, path: "component.json")
        let replacement = try PackageJSON.decode(after, path: "component.json")
        guard var baseline = original.objectValue, var candidate = replacement.objectValue,
              baseline.removeValue(forKey: "version") == .string(version),
              let proposed = candidate.removeValue(forKey: "version")?.stringValue,
              try PackageContract.precedes(version, proposed) else { return false }

        let prior = try ComponentConnectorPaths(manifest: original, files: old)
        let next = try ComponentConnectorPaths(manifest: replacement, files: new)
        let moving = prior.root == .legacy && next.root == .current
        guard moving || prior.root == next.root else { return false }
        let legacy = Root.legacy.rawValue + "/"
        let current = Root.current.rawValue + "/"
        func destination(_ path: String) -> String {
            moving && path.hasPrefix(legacy) ? current + path.dropFirst(legacy.count) : path
        }
        if moving {
            let entries = try original.entries("connectors", "component.json#")
            baseline["connectors"] = .array(try entries.map { entry in
                var fields = entry.objectValue ?? [:]
                fields["entry"] = .string(destination(try entry.field("entry")))
                return .object(fields)
            })
        }
        let raisedMinimum = baseline["minAidesVersion"] != candidate["minAidesVersion"]
        if raisedMinimum {
            // Do not silently cross a legacy execution boundary or accept an
            // arbitrary ABI change as part of a presentation-only release.
            let minimum = try original.field("minAidesVersion")
            let floor = HostCapability.widgetsAndConnectorsMinimum
            guard try !PackageContract.precedes(minimum, HostCapability.ecosystemMinimum),
                  try PackageContract.precedes(minimum, floor),
                  candidate["minAidesVersion"] == .string(floor) else { return false }
            baseline["minAidesVersion"] = .string(floor)
        }
        guard try TaskBasis.fingerprint(baseline) == TaskBasis.fingerprint(candidate) else { return false }

        let widgets = Set(try original.entries("widgets", "component.json#").map { try $0.field("entry") })
        var remaining = Set(new.keys)
        var addedPresentation = false
        for (path, bytes) in old {
            let target = destination(path)
            guard remaining.remove(target) != nil, let proposed = new[target] else { return false }
            if path == "component.json" || path.hasPrefix("locales/") || bytes == proposed { continue }
            if moving, let connector = prior.definitions[path], var updated = next.definitions[target]?.objectValue {
                if let operations = updated["operations"]?.arrayValue {
                    updated["operations"] = .array(operations.map(ActivationChoice.reviewedOperation))
                }
                guard try TaskBasis.fingerprint(connector) == TaskBasis.fingerprint(CJ.object(updated)) else { return false }
            } else if widgets.contains(path) {
                let existing = try PackageJSON.decode(bytes, path: path)
                let updated = try PackageJSON.decode(proposed, path: target)
                let presentation = try WidgetPresentation.parse(updated)
                guard updated["size"] != nil, presentation != nil || existing["widgetPresentation"] == nil,
                      try widgetBehavior(existing) == widgetBehavior(updated) else { return false }
                if presentation != nil && existing["widgetPresentation"] == nil { addedPresentation = true }
            } else {
                // Includes script bytes even when several operations share a file.
                return false
            }
        }
        return (!raisedMinimum || moving || addedPresentation) && remaining.allSatisfy { $0.hasPrefix("locales/") }
    }

    private static func widgetBehavior(_ page: CJ) throws -> String {
        var fields = page.objectValue ?? [:]
        fields["size"] = nil
        fields["widgetPresentation"] = nil
        return try TaskBasis.fingerprint(fields)
    }
}
