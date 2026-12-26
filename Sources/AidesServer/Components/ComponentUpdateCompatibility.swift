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
              source.version == item.manifest.version,
              let next = batch.files["component.json"],
              let previous = try? ComponentRead.entry(item, path: "component.json", registry: registry),
              var baseline = try? PackageJSON.decode(previous, path: "component.json").objectValue,
              var candidate = try? PackageJSON.decode(next, path: "component.json").objectValue,
              baseline.removeValue(forKey: "version") == .string(source.version),
              let version = candidate.removeValue(forKey: "version")?.stringValue,
              (try? PackageContract.precedes(source.version, version)) == true,
              baseline == candidate else { return false }

        func fixed(_ path: String) -> Bool {
            path != "component.json" && !path.hasPrefix("locales/")
        }
        let old = item.hashes.filter { fixed($0.key) }
        let new = batch.files.filter { fixed($0.key) }.mapValues(LocalImport.digest)
        // Do not silently repair a damaged installation or drop a language.
        return old == new && Set(item.hashes.keys).isSubset(of: batch.files.keys)
            && (try? registry.verifyContents(item)) != nil
    }
}
