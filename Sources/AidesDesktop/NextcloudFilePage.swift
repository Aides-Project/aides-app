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

/// The form sees only the file name and size. A temporary handle is confined
/// to this view and is substituted only for the two approved H1 actions.
struct NextcloudStagedFile {
    let id = UUID()
    let deadline = ContinuousClock.now + .seconds(600)
    let epoch: UUID
    let storage: ComponentStorageContext
    let row: ComponentJSON
    private let descriptor: ComponentJSON

    var name: String { descriptor.text("name") }
    var visible: ComponentJSON {
        .object(["file":.object(["name":.string(name),"size":descriptor["size"] ?? .null])])
    }

    init(output: ComponentJSON, row: ComponentJSON, storage: ComponentStorageContext, epoch: UUID) throws {
        guard storage.nextcloud?.allowed.contains("download") == true,
              output.text("status") == "ok", output.text("path").utf8.elementsEqual(row.text("path").utf8),
              output.items("items").count == 1, let checked = output.items("items").first,
              checked["code"]?.intValue == 200, checked.text("kind") == "file",
              checked.text("path").utf8.elementsEqual(row.text("path").utf8), checked["etag"] == row["etag"],
              let file = output["file"], file.text("kind") == "staged",
              Set(file.objectValue?.keys.map { $0 } ?? []) == ["kind","size","name","mediaType","digest","handle"],
              file.text("name").utf8.elementsEqual(row.text("name").utf8),
              file["size"] == row["size"], file["size"] == checked["size"],
              file.text("digest").wholeMatch(of:/[0-9a-f]{64}/) != nil,
              file.text("handle").wholeMatch(of:/[0-9a-f]{64}/) != nil
        else { throw ServerError.invalidResponse }
        self.epoch = epoch
        self.storage = storage
        self.row = row
        descriptor = file
    }

    static func canSave(_ name: String, original: String) -> Bool {
        (try? ComponentFilePin.validate(name)) != nil &&
            (name as NSString).pathExtension.lowercased() == (original as NSString).pathExtension.lowercased()
    }

    func matches(_ output: ComponentJSON) -> Bool {
        output["file"] == descriptor && output.text("name").utf8.elementsEqual(name.utf8) &&
            output["size"] == descriptor["size"]
    }

    func request(_ action: ComponentJSON, input: ComponentJSON, storage live: ComponentStorageContext,
                 epoch: UUID, fields: ComponentJSON, data: [String:ComponentJSON]) throws -> ComponentJSON {
        guard epoch == self.epoch, live == storage, deadline > .now,
              let files = live.nextcloud, files.accepts(action,readOnly:false),
              files.permits("download",row:row,listing:data["browse"],fields:fields),
              action["input"]?["handle"] == .string("$result.file"), input["handle"] == visible["file"]
        else { throw ComponentPage.Invalid.missingValue }
        switch action.fieldID {
        case "save":
            guard action["input"]?["directory"] == .string("$data.filelist.directory"),
                  input["directory"] == data["filelist"]?["directory"],
                  input.text("directory").wholeMatch(of:/[0-9a-f]{64}/) != nil,
                  action["input"]?["name"] == .string("$state.name"),
                  input.text("name").utf8.elementsEqual(fields.text("name").utf8),
                  Self.canSave(input.text("name"),original:name)
            else { throw ComponentPage.Invalid.missingValue }
        case "preview":
            guard action["input"]?["page"] == .string("$state.page"), input["page"] == fields["page"],
                  (1...500).contains(input["page"]?.intValue ?? 0),
                  WebDAVPreviewSupport.permits(name:name,size:row["size"]?.intValue,tag:row.text("etag"))
            else { throw ComponentPage.Invalid.missingValue }
        default: throw ComponentPage.Invalid.unsupported
        }
        return input.updating("handle",descriptor)
    }
}
