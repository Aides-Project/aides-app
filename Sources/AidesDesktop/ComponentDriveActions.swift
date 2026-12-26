import AidesCore
import Foundation
import SwiftUI

/// A snapshot for rendering. Invocation takes a fresh one from the live
/// connector. Service capabilities never grant access to files on the Mac.
struct ComponentDriveActions {
    private let profile: ComponentStorageProfile
    private var root = ""
    private var permitted = Set<String>()
    private var source = false
    private var output = false

    init(profile: ComponentStorageProfile, storage: ComponentStorageContext?, operations: [ComponentJSON]) {
        self.profile = profile
        guard let storage, storage.profile == profile, profile != .webdav,
              profile.acceptsResources(storage.binding.strings("resources")),
              let resource = storage.binding.strings("resources").first else { return }
        root = resource
        permitted = Set(operations.filter(storage.accepts).map(\.fieldID))
        guard permitted.contains("list") else { return }
        func actions(_ role: String) -> Set<String> {
            guard let grant = storage.binding["fileSelections"]?[role],
                  grant["resource"] == .string(resource) else { return [] }
            return Set(grant.strings("actions"))
        }
        let reads = actions("source")
        source = reads.contains("read") && reads.isSubset(of:["list","read"]) &&
            permitted.contains("read") && (permitted.contains("upload") || (profile == .dropbox && permitted.contains("replace")))
        output = actions("output") == ["create"] && !permitted.isDisjoint(with:["download","export"])
    }

    var canBrowse: Bool { permitted.contains("browse") }

    func mayOfferRecords(_ id: String, value: ComponentJSON, fields: ComponentJSON) -> Bool {
        profile == .onedrive && id == "browse" && current(value,fields:fields)
    }

    func labels(for key: String, copy: ComponentCopy) -> [String:String] {
        guard permitted.contains("browse"), let values = ComponentMessages.driveLabels(profile.rawValue)[key] else { return [:] }
        var labels = [String:String]()
        for value in values { labels[value] = copy.message("ui." + key + "." + value) }
        return labels
    }

    func permitsSource(_ action: ComponentJSON) -> Bool {
        guard action.fieldID == action.text("operation"), permitted.contains("browse") else { return false }
        return action.fieldID == "browse" || (action.fieldID == "list" && (source || output))
    }

    private func current(_ browse: ComponentJSON?, fields: ComponentJSON) -> Bool {
        guard let browse, !browse.text("version").isEmpty, permitted.contains("browse"),
              ["ok","empty","partial"].contains(browse.text("status")),
              browse["resource"] == .string(root), let folder = browse["folder"]?.stringValue else { return false }
        return folder == fields.text("folder")
    }

    private func canUpload(_ browse: ComponentJSON?) -> Bool {
        source && (profile == .onedrive || profile == .dropbox || browse?.flag("canAdd") == true)
    }

    /// Only request a local listing after the matching remote browse has
    /// succeeded. A single-file root has no use for an upload-only grant.
    func needsList(after browse: ComponentJSON?, fields: ComponentJSON) -> Bool {
        current(browse,fields:fields) && (output || canUpload(browse))
    }

    /// FileHost returns a single listing for both local roles. An output
    /// handle alone must not expose source rows to the declarative page.
    func projection(_ value: ComponentJSON, source id: String, browse: ComponentJSON?,
                    fields: ComponentJSON) -> ComponentJSON {
        if id == "browse" {
            guard current(value,fields:fields) else {
                let status = ["restricted","rateLimited"].contains(value.text("status")) ? value.text("status") : "unavailable"
                return .object(["status":.string(status), "items":.array([])])
                    .updating("retryAfter",value["retryAfter"])
            }
            return value
        }
        guard id == "list", needsList(after:browse,fields:fields) else { return .null }
        let local = canUpload(browse) ? value : .object(["items":.array([])])
        return local.updating("directory",output ? value["directory"] : nil)
    }

    func shows(_ node: ComponentJSON, page: ComponentPage, row: ComponentJSON,
               data: [String:ComponentJSON], fields: ComponentJSON) -> Bool {
        let browse = data["browse"]
        if profile == .dropbox {
            if node.fieldID == "replaceversion" { return false } // Shown with the selected destination.
            if ["replacing","replaceid"].contains(node.fieldID) || node.text("visibleWhen") == "replacing" && node.text("type") == "group" {
                return permitted.contains("replace") && canUpload(browse) && current(browse,fields:fields)
            }
        }
        if node.fieldID == "uploads" || node.text("source") == "list" ||
            node.text("text") == "@l10n:send.help" ||
            (node.text("type") == "row" && node.items("children").contains(where:{ $0.text("source") == "list" })) {
            return current(browse,fields:fields) && canUpload(browse)
        }
        let id: String
        switch (node.text("type"),node.fieldID) {
        case ("button",_): id = node.text("action")
        case ("number","page"): id = "preview"
        case ("input","newname"): id = "rename"
        case ("input","destination"): id = "destination"
        case ("toggle","creating"), ("input","newfolder"): id = "mkdir"
        case ("group",_) where node.text("visibleWhen") == "creating": id = "mkdir"
        default: return true
        }
        guard let action = page.action(id) else { return false }
        return allows(action,row:row,data:data,fields:fields)
    }

    private func allows(_ action: ComponentJSON, row: ComponentJSON,
                        data: [String:ComponentJSON], fields: ComponentJSON) -> Bool {
        let name = action.text("operation")
        guard permitted.contains(name), let browse = data["browse"], current(browse,fields:fields) else { return false }
        if name == "export" {
            let format = action["input"]?.text("format") ?? ""
            guard profile == .googledrive, ["pdf","docx","xlsx","pptx"].contains(format),
                  action.fieldID == "export" + format, row.strings("exportFormats").contains(format) else { return false }
        } else if name == "browse" {
            if action.fieldID == "search" { return profile == .onedrive && row == .null }
            guard action.fieldID == "destination", permitted.contains("move") else { return false }
        } else if name != action.fieldID { return false }
        switch name {
        case "mkdir": return row == .null && !browse.text("version").isEmpty
        case "replace":
            guard profile == .dropbox, canUpload(browse), row.text("handle").utf8.count == 64,
                  let target = replacementTargets(browse,fields:fields).first(where:{
                      $0.id == fields.text("replaceid") && $0.version == fields.text("replaceversion")
                  }) else { return false }
            return target.name.utf8.elementsEqual(row.text("name").utf8)
        case "read","upload":
            return canUpload(browse) && row.text("handle").utf8.count == 64 && !row.text("name").isEmpty
        default: break
        }
        guard !row.fieldID.isEmpty, !row.text("version").isEmpty,
              ["file","folder"].contains(row.text("type")) else { return false }
        let file = row.text("type") == "file"
        let bytes = row["size"]?.intValue ?? -1
        let downloadable = file && (0...(32 << 20)).contains(bytes) &&
            (profile == .onedrive || row.flag("downloadable"))
        let directory = output && data["list"]?.text("directory").utf8.count == 64
        switch name {
        case "details","rename","move","browse": return true
        case "versions": return file
        case "preview":
            guard downloadable, let limit = FilePreviewSupport.maximumBytes(for:row.text("title")) else { return false }
            return bytes <= limit
        case "download": return downloadable && directory
        case "export": return file && directory
        default: return false
        }
    }

    /// The review identifies a specific version in this page. A pasted
    /// object ID, previous search result or same name alone cannot select it.
    func replacementTargets(_ browse: ComponentJSON?, fields: ComponentJSON) -> [DriveReplacementPicker.Target] {
        guard profile == .dropbox, permitted.contains("replace"), canUpload(browse), fields.flag("replacing"),
              let browse, current(browse,fields:fields) else { return [] }
        let folder = browse.text("folder")
        var items = [DriveReplacementPicker.Target](), seen = Set<String>()
        for row in browse.items("items") where row.text("type") == "file" && row.flag("downloadable") {
            let id = row.fieldID, version = row.text("version"), name = row.text("title")
            guard id.wholeMatch(of:/id:[A-Za-z0-9_-]{1,128}/) != nil, version.wholeMatch(of:/[a-f0-9]{64}/) != nil,
                  row.text("path") == (folder.isEmpty ? id : folder + "/" + id), seen.insert(id).inserted,
                  !name.isEmpty, !name.contains("/"), !name.contains("\\"),
                  name.rangeOfCharacter(from:.controlCharacters) == nil,
                  !name.unicodeScalars.contains(where:{ $0.properties.isBidiControl }) else { return [] }
            items.append(.init(id:id,name:name,version:version))
        }
        return items
    }

    @MainActor func replacementPicker(for node: ComponentJSON, page: ComponentPage,
                                      data: [String:ComponentJSON], state: Binding<ComponentJSON>) -> DriveReplacementPicker? {
        guard profile == .dropbox, node.text("type") == "input", node.fieldID == "replaceid",
              page.action("replace")?["input"]?["id"] == .string("$state.replaceid"),
              page.action("replace")?["input"]?["version"] == .string("$state.replaceversion")
        else { return nil }
        return DriveReplacementPicker(targets:replacementTargets(data["browse"],fields:state.wrappedValue),state:state)
    }

    /// Revalidate resolved values, including row identity and the consumed
    /// review. Never turn a service-supplied title into another expression.
    func request(_ action: ComponentJSON, row: ComponentJSON, data: [String:ComponentJSON],
                 page: ComponentPage, form: inout ComponentActionForm) throws -> ComponentJSON {
        let prior = form.actionID, reviewed = form.submittedRow == row && form.submittedFields == form.fields
        let result = form.result
        let input = try form.begin(action,row:row,data:data,page:page)
        let invalid = ComponentPage.Invalid.missingValue
        guard allows(action,row:row,data:data,fields:form.fields), let browse = data["browse"] else { throw invalid }
        let name = action.text("operation")
        if name == "read" || name == "upload" || name == "replace" {
            guard data["list"]?.items("items").contains(row) == true, input["handle"] == row["handle"] else { throw invalid }
            if name == "read" {
                guard input == .object(["handle":.string(row.text("handle"))]) else { throw invalid }
                return input
            }
            guard reviewed, prior == "read", result?["handle"] == row["handle"],
                  result?["name"] == row["name"], result?.text("digest").utf8.count == 64,
                  input["name"] == result?["name"], input["digest"] == result?["digest"] else { throw invalid }
        } else if name != "mkdir", action.fieldID != "search" {
            guard browse.items("items").contains(row) else { throw invalid }
        }
        guard input["resource"] == browse["resource"] else { throw invalid }
        if name == "browse" {
            if action.fieldID == "search" {
                guard input["folder"] == browse["folder"], input["query"] == form.fields["query"] else { throw invalid }
                return input
            }
            guard input["folder"] == form.fields["destination"] else { throw invalid }
            return input
        }
        guard input["folder"] == browse["folder"] else { throw invalid }
        if name == "mkdir" || name == "upload" || name == "replace" {
            if name == "replace" {
                guard input["id"] == form.fields["replaceid"], input["version"] == form.fields["replaceversion"],
                      input["name"]?.stringValue?.utf8.elementsEqual(row.text("name").utf8) == true else { throw invalid }
            }
            guard input["folderVersion"] == browse["version"] else { throw invalid }
            return input
        }
        guard input["id"] == row["id"], input["version"] == row["version"] else { throw invalid }
        if name == "move" {
            guard reviewed, prior == "destination", result?["resource"] == input["resource"],
                  result?["folder"] == input["destination"], result?.text("version").isEmpty == false,
                  input["destinationVersion"] == result?["version"] else { throw invalid }
        }
        guard name == "download" || name == "export" else { return input }
        guard input["directory"] == data["list"]?["directory"], let title = row["title"]?.stringValue,
              !title.isEmpty, input["name"]?.stringValue?.utf8.elementsEqual(title.utf8) == true else { throw invalid }
        if name == "download" { return input }
        guard input["format"] == action["input"]?["format"] else { throw invalid }
        return input.updating("name",.string(title + "." + input.text("format")))
    }
}

extension ComponentClient {
    func driveActions(_ page: ComponentJSON) -> ComponentDriveActions? {
        guard page.text("kind") == "view",
              let connector = bindings.first(where:{ $0["id"] == page["connector"] }),
              let profile = ComponentStorageProfile(rawValue:connector.text("entry")), profile != .webdav else { return nil }
        let installation = installations.first { $0.fieldID == page.text("installation") }
        let operations = installation?["connectors"]?[profile.rawValue]?.items("operations") ?? []
        guard operations.contains(where:{ op in
            let execution = op["execution"]
            return execution?.text("adapter") == "host" && execution?.text("capability") == "service" &&
                execution?["profile"]?.fieldID == profile.rawValue
        }) else { return nil }
        return ComponentDriveActions(profile:profile,storage:storageContext(page),operations:operations)
    }
}
