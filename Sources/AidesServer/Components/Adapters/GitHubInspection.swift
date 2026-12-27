import AidesCore
import Foundation

/// New GitHub pull request inspections can report two separate outcomes.
/// Recognizing the descriptor never grants either read. Old scripts and
/// arbitrary groups of reads continue to require every dependency.
enum GitHubInspection {
    static func split(_ operation: CJ, binding: ComponentBinding, package: InstalledComponent) -> Bool {
        guard package.manifest.id == "github", binding.kind == .connector, binding.entry == "repository",
              let entry = package.manifest.connectors?.first(where: { $0.id == binding.entry }),
              let root = ComponentConnectorPaths.Root(entry: entry.entry),
              operation["id"] == .string("inspect"), operation["connection"] == .string("account"),
              operation["execution"]?["adapter"] == .string("javascript"),
              operation["execution"]?["script"] == .string(root.scripts + "inspect.js"),
              operation["execution"]?["reads"]?.strings == ["checks","comments"],
              operation["input"]?["properties"]?["headSource"] != nil,
              let required = operation["output"]?["required"]?.strings,
              Set(required).isSuperset(of:["checksStatus","commentsStatus","checksPages","commentsPages"]),
              let children = package.definition(binding)?["operations"]?.list else { return false }
        let paths = ["checks": "commits/{sha}/check-runs", "comments": "issues/{number}/comments"]
        return paths.allSatisfy { name, suffix in
            guard let child = children.first(where: { $0["id"] == .string(name) }),
                  child["connection"] == operation["connection"], OperationEligibility.permits(child,"script"),
                  let mapping = child["execution"] else { return false }
            return mapping["method"] == .string("GET") && mapping["adapter"] == .string("http") &&
                mapping["url"] == .string("https://api.github.com/repos/{owner}/{repo}/" + suffix) &&
                mapping["pagination"]?.strings == ["page","per_page"] &&
                mapping["query"]?.strings == ["page","per_page"]
        }
    }

    static func dependencies(_ operation: CJ, binding: ComponentBinding, package: InstalledComponent,
                             eligible: (String) -> Bool) -> Bool {
        let reads = operation["execution"]?["reads"]?.strings ?? []
        if split(operation,binding:binding,package:package) { return reads.contains(where:eligible) }
        return reads.allSatisfy(eligible)
    }

    /// Project the effective grant separately from the user's stored choices.
    /// An unavailable action cannot make the list or other action disappear.
    static func available(_ binding: ComponentBinding, in state: ServerState) -> Set<String> {
        guard let package = state.installed?[binding.component], package.manifest.id == "github",
              let connector = package.definition(binding), let operations = connector["operations"]?.list,
              let settings = state.components.settings[binding.id],
              let key = settings["connection"]?.uuid, let account = state.components.connections[key],
              account["installation"] == .string(binding.component), account["entry"] == .string(binding.entry),
              account["origin"] == .string("https://api.github.com"),
              (try? state.activeBinding(binding.id)) != nil else { return [] }
        let grants = Set(settings["operations"]?.strings ?? [])
        let enabled = operations.filter { op in
            grants.contains(op["id"]?.text ?? "") &&
                (try? state.checkConnection(account,id:key,operation:op,definition:connector)) != nil
        }
        let scripts = Set(enabled.filter { OperationEligibility.permits($0,"script") }.compactMap { $0["id"]?.stringValue })
        return Set(enabled.compactMap { op in
            guard dependencies(op,binding:binding,package:package,eligible:scripts.contains) else { return nil }
            return op["id"]?.stringValue
        })
    }
}
