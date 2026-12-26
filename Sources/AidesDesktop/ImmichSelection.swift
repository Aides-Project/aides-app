import AidesCore
import Foundation

/// One Immich user and one source album. An optional second album is the
/// destination of "add", never a second root for browsing or downloads.
enum ImmichSelection {
    static let transfers: Set<String> = ["list","read","upload","download"]
    static let upload = ServiceUploadSelection.transfer
    static let download: Set<String> = ["list","download"]

    static func uuid(_ raw: String) -> Bool {
        raw.wholeMatch(of:/[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/) != nil
    }

    static func validID(_ raw: String) -> Bool {
        guard raw.utf8.count == 73 || raw.utf8.count == 110 else { return false }
        let parts = raw.components(separatedBy:"/")
        return (2...3).contains(parts.count) && Set(parts).count == parts.count && parts.allSatisfy(uuid)
    }

    static func label(_ scope: String) -> String? {
        switch scope {
        case "albums.read": L10n.text("Browse photos in the selected album")
        case "albums.create": L10n.text("Create a new Immich album")
        case "albums.add": L10n.text("Add a photo to the chosen destination album")
        case "albums.remove": L10n.text("Remove a photo from the album and keep the original")
        case "assets.view": L10n.text("Preview individual photos on request")
        case "assets.upload": L10n.text("Upload a reviewed JPEG to this account")
        case "assets.download": L10n.text("Save a JPEG copy in the chosen folder")
        case "metadata.model": L10n.text("Allow a local model to read photo dates in a private album")
        default: nil
        }
    }

    static func permitted(_ service: ServiceResourceSelection, account: ComponentJSON?) -> Set<String> {
        guard service.entry == "immich", service.profile == "immich", let account, service.accepts(account),
              account.text("origin") == ComponentServiceSource.source("immich")?.origin,
              account.strings("scopes").contains("albums.read") else { return [] }
        let scopes = Set(account.strings("scopes"))
        let remote = Set(account.strings("serviceOperations"))
        let allowed = Set(service.operations.filter { op in
            guard let exec = op["execution"], exec.text("adapter") == "host", exec["version"]?.intValue == 1,
                  op.strings("resources") == ["album"],
                  op.strings("availability") == [op.fieldID == "metadata" ? "agent" : "view"] else { return false }
            let id = op.fieldID
            if ServiceUploadSelection.local.contains(id) {
                return exec.text("capability") == "file" && exec.text("action") == id &&
                    exec["profile"] == nil && op["connection"] == nil && op.strings("effects") == ["read"]
            }
            guard remote.contains(id), op.text("connection") == "immich", exec["profile"]?.fieldID == "immich",
                  exec.text("capability") == "service" else { return false }
            switch (id,exec.text("action")) {
            case ("browse","read"): return true
            case ("metadata","read"): return scopes.contains("metadata.model")
            case ("preview","read"): return scopes.contains("assets.view")
            case ("create","create"): return scopes.contains("albums.create")
            case ("add","update"): return scopes.contains("albums.add")
            case ("remove","update"): return scopes.contains("albums.remove")
            case ("download","create"): return scopes.contains("assets.download")
            case ("upload","create"): return scopes.contains("assets.upload")
            default: return false
            }
        }.map(\.fieldID))
        return constrained(allowed,source:true,output:true)
    }

    /// H1 uses a common list operation for both roles. Granting output alone
    /// must never unlock source access, and preview requires neither role.
    private static func constrained(_ selected: Set<String>, source: Bool, output: Bool) -> Set<String> {
        guard selected.contains("browse") else { return selected.intersection(["metadata"]) }
        var operations = selected.subtracting(transfers)
        if source && upload.isSubset(of:selected) { operations.formUnion(upload) }
        if output && download.isSubset(of:selected) { operations.formUnion(download) }
        return operations
    }

    static func fileRoles(_ binding: ComponentJSON, allowed: Set<String>) -> Set<String> {
        guard ServiceUploadSelection.resource(binding) != nil else { return [] }
        var roles = Set<String>()
        if upload.isSubset(of:allowed) { roles.insert("source") }
        if download.isSubset(of:allowed) { roles.insert("output") }
        return roles
    }

    private static func outputChosen(_ binding: ComponentJSON, files: ComponentFileChoices) -> Bool {
        if let pin = files.pins["output"] { return pin.name == nil }
        if let selection = files.remote["output"] {
            return selection.scope.folder && selection.scope.fields.strings("actions") == ["create"]
        }
        guard !files.removed.contains("output"), let resource = ServiceUploadSelection.resource(binding),
              let grant = binding["fileSelections"]?["output"] else { return false }
        return grant.text("resource") == resource && grant.strings("actions") == ["create"]
    }

    static func available(_ binding: ComponentJSON, allowed: Set<String>,
                          files: ComponentFileChoices = ComponentFileChoices()) -> Set<String> {
        guard let resource = ServiceUploadSelection.resource(binding) else { return [] }
        var operations = constrained(allowed,source:ServiceUploadSelection.chosen(binding,files:files),
                                     output:outputChosen(binding,files:files))
        if resource.components(separatedBy:"/").count != 3 { operations.remove("add") }
        return operations
    }

    static func validFiles(_ binding: ComponentJSON, files: ComponentFileChoices, allowed: Set<String>) -> Bool {
        let retained = Set(binding["fileSelections"]?.objectValue?.keys.map { $0 } ?? []).subtracting(files.removed)
        let roles = retained.union(files.roles)
        guard roles.isSubset(of:fileRoles(binding,allowed:allowed)), roles.isDisjoint(with:files.removed),
              !roles.contains("source") || ServiceUploadSelection.chosen(binding,files:files),
              !roles.contains("output") || outputChosen(binding,files:files) else { return false }
        let selected = Set(binding.strings("operations"))
        return selected.isSubset(of:available(binding,allowed:allowed,files:files)) &&
            selected == constrained(selected,source:true,output:true)
    }
}
