import AidesCore
import Foundation

/// Bind each H1 grant to the selected service resource. Only Immich also
/// supports an independently granted create-only output folder.
enum ServiceUploadSelection {
    static let local: Set<String> = ["list", "read"]
    static let transfer = local.union(["upload"])

    static func handles(_ entry: String) -> Bool { ["paperless","wordpress","immich"].contains(entry) }

    static func validID(_ value: String, entry: String) -> Bool {
        if entry == "immich" { return ImmichSelection.validID(value) }
        if entry == "wordpress" { return value.wholeMatch(of:/[1-9][0-9]{0,14}/) != nil }
        guard entry == "paperless" else { return false }
        guard let id = Int32(value) else { return false }
        return id > 0 && String(id) == value
    }

    static func resource(_ binding: ComponentJSON) -> String? {
        let values = binding.items("resources")
        guard values.count == 1, let id = values.first?.stringValue, validID(id,entry:binding.text("entry")) else { return nil }
        return id
    }

    static func permitted(_ service: ServiceResourceSelection, account: ComponentJSON?) -> Set<String> {
        let entry = service.entry
        if entry == "immich" { return ImmichSelection.permitted(service,account:account) }
        let wordpress = entry == "wordpress"
        guard handles(entry), service.profile == entry, let account, service.accepts(account),
              account.text("origin") == ComponentServiceSource.source(entry)?.origin,
              account.strings("scopes").contains(wordpress ? "posts.read" : "documents.read") else { return [] }
        let scopes = Set(account.strings("scopes"))
        let remote = Set(account.strings("serviceOperations"))
        let result = Set(service.operations.filter { op in
            guard let exec = op["execution"], exec.text("adapter") == "host", exec["version"]?.intValue == 1,
                  op.strings("resources") == [wordpress ? "service" : "tag"] else { return false }
            let id = op.fieldID
            let callers = Set(op.strings("availability"))
            if local.contains(id) {
                return exec.text("capability") == "file" && exec.text("action") == id &&
                    exec["profile"] == nil && op["connection"] == nil &&
                    callers == ["view"] && op.strings("effects") == ["read"]
            }
            guard remote.contains(id), op.text("connection") == entry, exec["profile"]?.fieldID == entry,
                  exec.text("capability") == "service" else { return false }
            if wordpress {
                return id != "upload" || (exec.text("action") == "create" &&
                    callers == ["view"] && scopes.contains("media.upload"))
            }
            guard callers.contains("view"),
                  callers == ["view"] || (id == "search" && callers == ["view","agent"]) ||
                    (id == "count" && callers == ["view","widget"]) else { return false }
            switch (id, exec.text("action")) {
            case ("search","read"), ("count","read"), ("versions","read"): return true
            case ("preview","read"): return scopes.contains("documents.preview")
            case ("compare","read"), ("update","update"): return scopes.contains("documents.edit")
            case ("upload","create"), ("task","read"): return scopes.contains("documents.upload")
            default: return false
            }
        }.map(\.fieldID))
        return transfer.isSubset(of:result) ? result : result.subtracting(transfer)
    }

    static func hasSource(_ binding: ComponentJSON) -> Bool {
        guard let tag = resource(binding), let grant = binding["fileSelections"]?["source"],
              grant.text("resource") == tag else { return false }
        // The catalog omits local file paths and pin type. The host checks
        // that read alone identifies a single file when listing the source.
        let actions = Set(grant.strings("actions"))
        return actions == local || actions == ["read"]
    }

    static func chosen(_ binding: ComponentJSON, files: ComponentFileChoices) -> Bool {
        guard files.roles.contains("source") else {
            return !files.removed.contains("source") && hasSource(binding)
        }
        let single = files.pins["source"]?.name != nil || files.remote["source"]?.scope.folder == false
        return files.actions == local || (single && files.actions == ["read"])
    }

    static func validFiles(_ binding: ComponentJSON, files: ComponentFileChoices, allowed: Set<String>) -> Bool {
        if binding.text("entry") == "immich" {
            return ImmichSelection.validFiles(binding,files:files,allowed:allowed)
        }
        let retained = Set(binding["fileSelections"]?.objectValue?.keys.map { $0 } ?? []).subtracting(files.removed)
        guard retained.union(files.roles).isSubset(of:["source"]) else { return false }
        let picking = files.roles.contains("source")
        guard picking || retained.contains("source") else { return true }
        return resource(binding) != nil && transfer.isSubset(of:allowed) &&
            chosen(binding,files:files)
    }

    static func clearFiles(_ binding: ComponentJSON, files: inout ComponentFileChoices) {
        files = ComponentFileChoices()
        files.removed = Set(binding["fileSelections"]?.objectValue?.keys.map { $0 } ?? [])
    }
}
