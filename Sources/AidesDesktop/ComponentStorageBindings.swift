import AidesCore
import SwiftUI

extension ComponentStorageProfile {
    func accounts(in rows: [ComponentJSON], installation: String) -> [ComponentJSON] {
        rows.filter { $0.text("installation") == installation && Self.account($0) == self }
    }

    func acceptsResources(_ resources: [String]) -> Bool {
        guard resources.count == 1 else { return false }
        if self == .webdav { return resources == ["dav"] }
        if self == .googledrive {
            return resources[0].lowercased() != "root" &&
                resources[0].wholeMatch(of: /[A-Za-z0-9_-]{1,200}/) != nil
        }
        let ids = resources[0].components(separatedBy:"/")
        if self == .dropbox {
            return ids.count == 3 && ids[0].wholeMatch(of:/dbid:[A-Za-z0-9_-]{1,128}/) != nil &&
                ids[1].wholeMatch(of:/[0-9]{1,32}/) != nil && ids[2].wholeMatch(of:/id:[A-Za-z0-9_-]{1,128}/) != nil
        }
        return ids.count == 2 && ids[1].lowercased() != "root" &&
            ids.allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9_!=-]{1,200}/) != nil }
    }

    func allowsCloud(_ account: ComponentJSON?) -> Bool {
        guard let account, Self.account(account) == self else { return false }
        guard self != .googledrive, self != .dropbox else { return false }
        let required = self == .onedrive ? ["drive.agent"] : ["dav.agent","dav.cloud"]
        return Set(account.strings("scopes")).isSuperset(of:required)
    }

    /// The account is an upper bound only. Source grants are read-only,
    /// output grants are create-only, and neither is implied by remote access.
    func fileRoles(_ account: ComponentJSON?) -> Set<String> {
        guard let account, Self.account(account) == self else { return [] }
        let scopes = Set(account.strings("scopes"))
        guard scopes.contains(required) else { return [] }
        var roles = Set<String>()
        if self == .googledrive {
            guard allows(account.strings("scopes")) else { return [] }
            if scopes.contains("drive.write") { roles.insert("source") }
            if scopes.contains("drive.read") { roles.insert("output") }
        } else if self == .dropbox {
            let allowed = Set(account.strings("serviceOperations"))
            guard allows(account.strings("scopes")), allowed.contains("browse"), scopes.contains("files.content.read")
            else { return [] }
            if allowed.contains("download") { roles.insert("output") }
            if scopes.contains("files.content.write"), !allowed.isDisjoint(with:["upload","replace"]) { roles.insert("source") }
        } else if self == .onedrive {
            if scopes.isSuperset(of:["drive.upload","drive.write"]) { roles.insert("source") }
            if scopes.contains("drive.download") { roles.insert("output") }
        } else if scopes.contains("dav.read") {
            if !scopes.isDisjoint(with:["dav.create","dav.replace"]) { roles.insert("source") }
            roles.insert("output")
        }
        return roles
    }

    func permitted(_ operations: [ComponentJSON], account: ComponentJSON?) -> Set<String> {
        guard let account, Self.account(account) == self else { return [] }
        let scopes = Set(account.strings("scopes"))
        guard scopes.contains(required) else { return [] }
        if (self == .googledrive || self == .dropbox) && !allows(account.strings("scopes")) { return [] }
        let roles = fileRoles(account)
        return Set(operations.filter { op in
            guard let exec = op["execution"], exec.text("adapter") == "host",
                  exec["version"]?.intValue == 1 else { return false }
            let action = exec.text("action")
            if self == .dropbox {
                return permitsDropbox(op,execution:exec,account:account,roles:roles)
            }
            if self == .googledrive {
                guard op.strings("availability") == ["view"] else { return false }
                if exec.text("capability") == "file" {
                    guard op.fieldID == action else { return false }
                } else if exec.text("capability") != "service" { return false }
            }
            if exec.text("capability") == "file" {
                guard op["connection"] == nil, exec["profile"] == nil,
                      op.strings("availability") == ["view"] else { return false }
                switch action {
                case "list": return !roles.isEmpty
                case "read": return roles.contains("source")
                case "preview", "create": return self == .webdav && roles.contains("output")
                default: return false
                }
            }
            guard op.text("connection") == rawValue else { return false }
            if exec.text("capability") == "account" { return action == "status" }
            guard exec["profile"]?.fieldID == rawValue else { return false }
            if exec.text("capability") == "sync" {
                return action == "refresh" && op.fieldID == "refresh" &&
                    scopes.contains(self == .onedrive ? "drive.sync" : "dav.sync")
            }
            guard exec.text("capability") == "service" else { return false }
            switch (self,action,op.fieldID) {
            case (.googledrive,"read","browse"), (.googledrive,"read","details"): return true
            case (.googledrive,"read","preview"), (.googledrive,"create","download"): return scopes.contains("drive.read")
            case (.googledrive,"create","export"): return scopes.isSuperset(of:["drive.read","drive.export"])
            case (.googledrive,"create","upload"): return roles.contains("source")
            case (.onedrive,"read","browse"), (.onedrive,"read","details"), (.onedrive,"read","versions"),
                 (.onedrive,"read","recent"), (.webdav,"read","browse"), (.webdav,"read","capabilities"),
                 (.webdav,"read","inspect"): return true
            case (.onedrive,"read","preview"), (.onedrive,"create","download"), (.webdav,"read","download"),
                 (.webdav,"read","previewfile"):
                return roles.contains("output")
            case (.onedrive,"create","upload"): return roles.contains("source")
            case (.onedrive,"create","mkdir"), (.onedrive,"update","rename"), (.onedrive,"update","move"):
                return scopes.contains("drive.write")
            case (.webdav,"create","upload"): return scopes.isSuperset(of:["dav.create","dav.read"])
            case (.webdav,"create","copy"), (.webdav,"create","mkdir"): return scopes.contains("dav.create")
            case (.webdav,"update","replace"): return scopes.isSuperset(of:["dav.replace","dav.read"])
            case (.webdav,"update","move"): return scopes.contains("dav.move")
            case (.webdav,"read","snapshot"): return scopes.contains("dav.sync")
            default: return false
            }
        }.map(\.fieldID))
    }
}

extension ComponentStorageProfile {
    /// The paired catalog reflects the signed action table and current account.
    /// Local roles are additional grants, never inferred from a remote scope.
    private func permitsDropbox(_ op: ComponentJSON, execution: ComponentJSON,
                                account: ComponentJSON, roles: Set<String>) -> Bool {
        let id = op.fieldID, action = execution.text("action")
        let callers = Set(op.strings("availability"))
        if execution.text("capability") == "file" {
            guard op["connection"] == nil, execution["profile"] == nil, callers == ["view"],
                  id == action, op.strings("effects") == ["read"], op.strings("resources") == ["folder"]
            else { return false }
            return id == "list" && !roles.isEmpty || id == "read" && roles.contains("source")
        }
        guard account.strings("serviceOperations").contains(id), op.text("connection") == "dropbox",
              execution["profile"]?.fieldID == "dropbox" else { return false }
        if id == "refresh" {
            return callers == ["automation"] && execution.text("capability") == "sync" && action == "refresh"
        }
        guard execution.text("capability") == "service",
              callers == ["view"] || (id == "recent" && callers == ["view","widget"]) else { return false }
        let scopes = account.strings("scopes")
        switch (action,id) {
        case ("read","browse"), ("read","details"), ("read","versions"), ("read","recent"): return true
        case ("read","preview"), ("create","download"): return scopes.contains("files.content.read")
        case ("create","upload"), ("update","replace"): return roles.contains("source")
        case ("create","mkdir"), ("update","rename"), ("update","move"): return scopes.contains("files.content.write")
        default: return false
        }
    }
}

extension BindingDraft {
    mutating func selectStorage(_ profile: ComponentStorageProfile, account: String,
                                folder: String? = nil, files: inout ComponentFileChoices) {
        if account == value.text("connection") && folder == nil { return }
        let next = profile == .webdav ? "dav" : (folder ?? "")
        let resources = account.isEmpty || next.isEmpty ? [] : [next]
        guard account != value.text("connection") || resources != value.strings("resources") else { return }
        files = ComponentFileChoices()
        files.removed = Set(value["fileSelections"]?.objectValue?.keys.map { $0 } ?? [])
        value = value.updating("connection",account.isEmpty ? nil : .string(account))
            .updating("resources",.array(resources.map(ComponentJSON.string)))
            .updating("operations",.array([])).updating("eligible",.bool(false))
    }

    func validStorage(_ profile: ComponentStorageProfile, account: ComponentJSON?,
                      files: ComponentFileChoices) -> Bool {
        guard let account, value.text("connection") == account.fieldID, value["installation"] == account["installation"],
              ComponentStorageProfile.account(account) == profile, value.text("entry") == profile.rawValue,
              profile.acceptsResources(value.strings("resources")),
              !value.flag("eligible") || profile.allowsCloud(account) else { return false }
        if profile == .onedrive || profile == .dropbox {
            guard value.items("resources").count == 1, profile.allows(account.strings("scopes")) else { return false }
        }
        let roles = profile.fileRoles(account)
        guard files.roles.isSubset(of:roles),
              !files.roles.contains("source") || (!files.actions.isEmpty && files.actions.isSubset(of:["list","read"])) else {
            return false
        }
        for (role,grant) in value["fileSelections"]?.objectValue ?? [:] where !files.removed.contains(role) && !files.roles.contains(role) {
            guard roles.contains(role), grant.text("resource") == value.strings("resources").first,
                  Set(grant.strings("actions")).isSubset(of:role == "source" ? ["list","read"] : ["create"]) else { return false }
        }
        return true
    }
}

struct ComponentStorageResources: View {
    let profile: ComponentStorageProfile
    let account: ComponentJSON?
    @Binding var draft: BindingDraft
    @Binding var files: ComponentFileChoices
    let client: ComponentClient
    let revision: Int

    var body: some View {
        if let account {
            Text(verbatim:profile.title + " · " + account.fieldName + " · " + String(account.fieldID.prefix(8)))
                .desktopUIFont(.headline).textSelection(.enabled)
            if profile == .dropbox {
                DropboxResourcePicker(client:client,revision:revision,account:account,draft:$draft,files:$files)
                    .id(account.fieldID + client.epoch.uuidString)
            } else if profile == .onedrive {
                VStack(alignment: .leading, spacing: 6) {
                    let folder = Binding<String>(get: { draft.value.strings("resources").joined(separator: ", ") },
                        set: { draft.selectStorage(profile, account: account.fieldID, folder: $0, files: &files) })
                    DesktopEditableField(L10n.text("Drive ID / folder item ID"), text: folder, placeholder: "drive-id/folder-item-id",
                                         onRevert: { [old = draft, previous = files] in
                        // A changed folder may already have discarded a remote file ticket.
                        // Never restore one after revocation.
                        if draft.revertResourceEdit(to: old), previous.remote.isEmpty { files = previous }
                    })
                    Text(L10n.text("Use one case-sensitive ID pair. The drive root is excluded. Changing folders clears previous permissions."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    if !profile.acceptsResources(draft.value.strings("resources")) {
                        Text(L10n.text("Enter the drive ID and folder item ID separated by a single slash."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                    }
                    Text(L10n.text("For another folder, add a separate binding. Check the account and both IDs before granting access."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    if profile.fileRoles(account).contains("source") {
                        Text(L10n.text("Uploads create new files only. A name conflict stops the upload."))
                            .desktopUIFont(.callout)
                    }
                }
            } else {
                Text(L10n.text("Only the WebDAV folder registered with this account is available. Replacement requires a matching version and approval."))
                    .desktopUIFont(.callout)
            }
        }
        Text(L10n.text("Changing accounts clears operation, file and cloud approval choices for this binding."))
            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
    }
}
