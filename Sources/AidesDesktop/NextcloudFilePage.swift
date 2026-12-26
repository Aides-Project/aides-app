import AidesCore
import Foundation

/// Share the WebDAV layout, never its account, root or operation grants.
struct NextcloudFilePage: Equatable {
    let root: String
    let allowed: Set<String>

    init?(package: ComponentJSON, binding: ComponentJSON, account: ComponentJSON) {
        guard package["manifest"]?.fieldID == "webdav", !package.flag("invalid"), !package.flag("incompatible"),
              package["id"] == binding["installation"], binding.text("entry") == "nextcloud",
              binding["connection"] == account["id"], binding.items("resources").count == 1,
              let root = binding.items("resources").first?.stringValue, NextcloudChoice.valid(root,entry:"nextcloud"),
              let service = ServiceResourceSelection(connector:package["connectors"]?["nextcloud"],
                  entry:"nextcloud",installation:package.fieldID),
              service.profile == "nextcloud", service.origin == "https://nextcloud.invalid",
              service.accepts(account), account.strings("scopes").contains("dav.list") else { return nil }
        let purposes = Self.purposes(binding,root:root)
        guard purposes.contains("display") else { return nil }
        self.root = root
        let chosen = service.permitted(account).intersection(binding.strings("operations"))
        let roles = NextcloudFileAccess.roles(account,root:root).filter {
            binding["fileSelections"]?[$0]?["resource"]?.stringValue?.utf8.elementsEqual(root.utf8) == true
        }
        var permitted = NextcloudFileAccess.permitted(chosen,binding:binding,files:ComponentFileChoices(),roles:roles)
        let scopes = Set(account.strings("scopes"))
        if !scopes.contains("dav.read") { permitted.subtract(["previewfile","download","upload","replace","digest"]) }
        if !scopes.contains("dav.versions") { permitted.remove("versions") }
        if !purposes.contains("storage") || !permitted.isSuperset(of:["download","filelist"]) {
            permitted.remove("save")
        }
        if !permitted.contains("download") { permitted.remove("preview") }
        if permitted.isDisjoint(with:["upload","replace","digest","save"]) { permitted.remove("filelist") }
        let validated = service.operations.filter { op in
            guard permitted.contains(op.fieldID), op.strings("resources") == ["dav"],
                  op.strings("availability").contains("view"), let exec = op["execution"],
                  exec.text("adapter") == "host", exec["version"]?.intValue == 1 else { return false }
            let action = exec.text("action")
            if let local = ["filelist":"list","save":"create","digest":"read","preview":"preview"][op.fieldID] {
                return op["connection"] == nil && exec["profile"] == nil && op.strings("availability") == ["view"] &&
                    exec.text("capability") == "file" && action == local
            }
            guard op.text("connection") == "nextcloud", exec["profile"]?.fieldID == "nextcloud",
                  exec.text("capability") == "service" else { return false }
            switch op.fieldID {
            case "upload","copy","mkdir": return action == "create"
            case "move","replace": return action == "update"
            case "previewfile","download","versions": return action == "read" && op.strings("availability") == ["view"]
            case "inspect","snapshot","capabilities","browse": return action == "read"
            default: return false
            }
        }
        allowed = Set(validated.map(\.fieldID))
        guard allowed.contains("browse") else { return nil }
    }

    private static func purposes(_ binding: ComponentJSON, root: String) -> Set<String> {
        let user = Set(binding["dataPurposes"] == nil ? ["display"] : binding.strings("dataPurposes"))
        guard let rules = binding["resourcePurposes"], rules != .null else { return user }
        guard let rule = rules.objectValue?.first(where:{ $0.key.utf8.elementsEqual(root.utf8) }) else { return [] }
        return user.intersection(rule.value.arrayValue?.compactMap(\.stringValue) ?? [])
    }

    func accepts(_ action: ComponentJSON, readOnly: Bool) -> Bool {
        let id = action.fieldID
        return id == action.text("operation") && allowed.contains(id) &&
            readOnly == (id == "browse" || id == "filelist")
    }

    func projection(_ value: ComponentJSON, source: String) -> ComponentJSON {
        guard source == "filelist" else { return value }
        let sourceGranted = !allowed.isDisjoint(with:["digest","upload","replace"])
        var local = sourceGranted ? value : .object(["items":.array([])])
        local = local.updating("directory",allowed.contains("save") ? value["directory"] : nil)
        return local
    }

    func permits(_ id: String, row: ComponentJSON, listing: ComponentJSON?, fields: ComponentJSON) -> Bool {
        guard allowed.contains(id) else { return false }
        guard ["download","versions","previewfile"].contains(id) else { return true }
        guard let listing, ["ok","partial"].contains(listing.text("status")),
              let folder = listing["path"]?.stringValue, folder.utf8.elementsEqual(fields.text("path").utf8),
              row.text("kind") == "file", row["code"]?.intValue == 200,
              WebDAVPreviewSupport.strong(row.text("etag")),
              let name = row["name"]?.stringValue, (try? ComponentFilePin.validate(name)) != nil,
              row.text("path").utf8.elementsEqual(((folder.isEmpty ? "" : folder + "/") + name).utf8),
              listing.items("items").contains(where:{ $0 == row && $0.text("path").utf8.elementsEqual(row.text("path").utf8) })
        else { return false }
        if id == "versions" { return true }
        guard let size = row["size"]?.intValue, (0...(32 << 20)).contains(size) else { return false }
        return id == "download" || WebDAVPreviewSupport.permits(name:name,size:size,tag:row.text("etag"))
    }
}

extension ComponentClient {
    func isNextcloudFiles(_ page: ComponentJSON) -> Bool {
        page.text("kind") == "view" && bindings.contains {
            $0["id"] == page["connector"] && $0.text("entry") == "nextcloud"
        }
    }
}
