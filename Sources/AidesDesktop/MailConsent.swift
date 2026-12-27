import AidesCore
import Foundation

/// These are the four browser consent routes. Only MailOAuthProvider's two
/// non-Google routes can also be bound to a scheduled inbox or widget.
enum MailConsent: String, CaseIterable {
    case fastmail, outlook, gmail, gmailagent

    var google: Bool { self == .gmail || self == .gmailagent }
    var origin: String {
        switch self {
        case .gmail: ComponentOAuthService.gmail.origin
        case .gmailagent: ComponentOAuthService.gmailagent.origin
        case .fastmail: ComponentOAuthService.fastmail.origin
        case .outlook: ComponentOAuthService.outlook.origin
        }
    }

    var scopes: [String] {
        if self == .gmailagent { return GmailAgentPermissions.scopes }
        var values = ["mail.list","mail.body","mail.attachment","mail.organize","mail.trash"]
        if self != .outlook { values += ["mail.folderRename","mail.folderDelete"] }
        values += ["mail.draft","mail.send"]
        if !google { values += ["mail.agent","mail.local","mail.cloud","mail.sync"] + MailWidgetCounter.optionalScopes }
        return values
    }

    func matches(_ choices: [ComponentJSON]) -> Bool {
        choices.count == 1 && choices[0].fieldID == rawValue && choices[0].text("origin") == origin
    }

    func matches(_ account: ComponentJSON) -> Bool {
        account.text("entry") == rawValue && account.text("declaration") == rawValue &&
            account.text("method") == "oauth" && account.text("origin") == origin
    }

    func accepts(_ profile: ComponentJSON) -> Bool {
        guard profile.fieldID == rawValue, profile.text("declaration") == rawValue,
              profile.text("origin") == origin, profile.text("callbackPath") == "/oauth/" + rawValue,
              !profile.flag("standard"), profile.flag("verifiesIdentity"),
              let local = Self.values(profile, "scopes"), !local.isEmpty else { return false }
        switch self {
        case .gmail, .gmailagent:
            return profile.text("issuer") == "https://accounts.google.com" &&
                profile.text("authorizationURL") == "https://accounts.google.com/o/oauth2/v2/auth"
        case .fastmail:
            return profile.text("issuer") == origin && profile.text("authorizationURL") == origin + "/oauth/authorize"
        case .outlook:
            if profile["externalScopes"] != nil {
                let mail: Set<String> = ["Mail.ReadBasic","Mail.Read","Mail.ReadWrite","Mail.Send"]
                guard let ceiling = Self.values(profile,"externalScopes"),
                      ceiling.isSuperset(of:Self.graphBase), !ceiling.isDisjoint(with:mail),
                      ceiling.isSubset(of:Self.graphBase.union(mail)) else { return false }
            }
            return profile["issuer"] == nil &&
                profile.text("authorizationURL") == "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"
        }
    }

    private static func values(_ profile: ComponentJSON, _ key: String) -> Set<String>? {
        let values = Set(profile.strings(key))
        guard !values.contains(""), profile[key]?.arrayValue?.count == values.count else { return nil }
        return values
    }

    /// Check the capability, caller and profile on the actual installed
    /// connector. Never infer consent from a service label or scope name alone.
    func offered(_ profile: ComponentJSON, connector: ComponentJSON?) -> [String] {
        guard accepts(profile), matches(ComponentAccountDraft.declarations(connector)) else { return [] }
        let operations = connector?.items("operations") ?? []
        let host = Set(profile.strings("scopes")).intersection(scopes)
        var choices = Set<String>()
        if self == .gmailagent {
            for row in operations {
                guard let action = GmailAgentPermissions.Operation(rawValue: row.fieldID), action.accepts(row) else { continue }
                if action == .find { choices.formUnion(["mail.agent","mail.list","mail.local"]) }
                choices.formUnion(action.required)
            }
            choices.formIntersection(host)
            guard choices.isSuperset(of: ["mail.agent","mail.list","mail.local"]) else { return [] }
            if !choices.isSuperset(of: ["mail.draft","mail.send","mail.body","mail.attachment","mail.forward"]) {
                choices.subtract(["mail.forward","mail.attachment"])
            }
        } else {
            for row in operations {
                if let scope = viewPermission(row) { choices.insert(scope) }
                if !google && ["find","extract"].contains(row.fieldID) &&
                    MailWidgetCounter.isService(row,provider:rawValue,action:"read",caller:"agent") {
                    choices.formUnion(["mail.agent","mail.local","mail.cloud",row.fieldID == "find" ? "mail.list" : "mail.body"])
                }
                if !google && row.fieldID == "refresh" &&
                    MailWidgetCounter.isService(row,provider:rawValue,action:"refresh",caller:"automation") {
                    choices.formUnion(MailWidgetCounter.prerequisites)
                }
            }
            if !google { choices.formUnion(MailWidgetCounter.offered(by:connector,provider:rawValue)) }
            choices.formIntersection(host)
            if self == .outlook, profile["externalScopes"] != nil {
                guard let ceiling = Self.values(profile,"externalScopes") else { return [] }
                let writes = ["mail.organize","mail.trash","mail.draft"]
                let reads = ["mail.body","mail.attachment"]
                if !ceiling.contains("Mail.Send") { choices.remove("mail.send") }
                if !ceiling.contains("Mail.ReadWrite") { choices.subtract(writes) }
                if choices.isDisjoint(with:writes) && !ceiling.contains("Mail.Read") { choices.subtract(reads) }
                if choices.isDisjoint(with:writes + reads) && !ceiling.contains("Mail.ReadBasic") { return [] }
            }
            if !choices.contains("mail.list") { choices.remove("mail.sync") }
            if !choices.contains("mail.sync") { choices.subtract(MailWidgetCounter.optionalScopes) }
            if !choices.contains("mail.agent") || choices.isDisjoint(with:["mail.cloud","mail.local"]) ||
                choices.isDisjoint(with:["mail.list","mail.body"]) {
                choices.subtract(["mail.agent","mail.cloud","mail.local"])
            }
            guard !choices.isDisjoint(with: Self.primary) else { return [] }
        }
        if !choices.contains("mail.draft") { choices.remove("mail.send") }
        return scopes.filter(choices.contains)
    }

    private func viewPermission(_ op: ComponentJSON) -> String? {
        let execution = op["execution"]
        guard op.text("connection") == rawValue, execution?.text("adapter") == "host",
              execution?["version"]?.intValue == 1, execution?.text("capability") == "service",
              execution?["profile"]?.fieldID == rawValue,
              op.strings("availability") == ["view"] || (!google && ["change","trash"].contains(op.fieldID) &&
                Set(op.strings("availability")) == ["view","agent"]) else { return nil }
        switch (op.fieldID,execution?.text("action")) {
        case ("inbox","read"), ("folders","read"), ("thread","read"), ("history","read"): return "mail.list"
        case ("open","read"), ("compose","read"): return "mail.body"
        case ("attachments","read"), ("attachmentpreview","read"), ("attachmentsave","create"), ("attach","create"): return "mail.attachment"
        case ("change","update"): return "mail.organize"
        case ("trash","update"): return "mail.trash"
        case ("folderrename","update"): return "mail.folderRename"
        case ("folderdelete","delete"): return "mail.folderDelete"
        case ("draft","create"), ("localdraft","create"), ("localdrafts","read"), ("localopen","read"), ("reopen","read"): return "mail.draft"
        case ("send","send"): return "mail.send"
        default: return nil
        }
    }

    private static let primary: Set<String> = ["mail.list","mail.body","mail.attachment","mail.organize",
        "mail.trash","mail.folderRename","mail.folderDelete","mail.draft"]

    func valid(_ values: [String], profile: ComponentJSON? = nil) -> Bool {
        let selected = Set(values)
        guard selected.count == values.count, selected.isSubset(of:scopes),
              !selected.isDisjoint(with:Self.primary),
              !selected.contains("mail.send") || selected.contains("mail.draft") else { return false }
        if self == .gmailagent {
            guard GmailAgentPermissions.validSelection(values) else { return false }
        } else {
            guard MailWidgetCounter.validSelection(values),
                  !selected.contains("mail.sync") || selected.contains("mail.list"),
                  selected.contains("mail.agent") == !selected.isDisjoint(with:["mail.local","mail.cloud"]),
                  !selected.contains("mail.agent") || !selected.isDisjoint(with:["mail.list","mail.body"]) else { return false }
        }
        guard let profile else { return true }
        guard accepts(profile), selected.isSubset(of:profile.strings("scopes")) else { return false }
        guard profile["externalScopes"] != nil else { return true }
        guard let ceiling = Self.values(profile,"externalScopes") else { return false }
        return requested(selected).isSubset(of:ceiling)
    }

    /// The browser request must match the permissions the user just saw.
    /// Pre-callback hosts did not return a profile to the initiating client.
    func verifies(_ url: URL, profile: ComponentJSON, response: ComponentJSON, fields: ComponentJSON) -> Bool {
        let selected = fields.strings("scopes")
        guard fields.text("entry") == rawValue, fields["scopes"]?.arrayValue?.count == selected.count,
              valid(selected,profile:profile),
              let items = URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,
              Set(items.map(\.name)).count == items.count else { return false }
        let query = Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
        guard let request = query["scope"]?.components(separatedBy:" "),
              Set(request).count == request.count, query["code_challenge_method"] == "S256" else { return false }
        if google && (query["include_granted_scopes"] != "false" || query["access_type"] != "offline") { return false }
        if google, profile["externalScopes"] != nil {
            guard response["id"] == profile["id"], response["externalScopes"] == profile["externalScopes"]
            else { return false }
        }
        if self == .outlook {
            guard response["id"] == profile["id"], response["externalScopes"] == profile["externalScopes"],
                  query["prompt"] == "select_account" else { return false }
        }
        let expected = requested(Set(selected))
        // Prior Fastmail builds requested only the two JMAP scopes (plus
        // submission if approved). This exception can never add a permission.
        return Set(request) == expected || (self == .fastmail && Set(request) == expected.subtracting(["offline_access"]))
    }

    private static let graphBase: Set<String> = ["openid","offline_access","User.Read"]

    /// Show and verify the exact request, including provider scopes that may
    /// grant more than an individual local switch. Never round up to a broader
    /// approved Graph tier just because a lower tier is missing.
    func requested(_ selected: Set<String>) -> Set<String> {
        let write = !selected.isDisjoint(with:["mail.organize","mail.trash"])
        let send = selected.contains("mail.send")
        let draft = selected.contains("mail.draft")
        switch self {
        case .fastmail:
            var result: Set<String> = ["urn:ietf:params:jmap:core","urn:ietf:params:jmap:mail","offline_access"]
            if send { result.insert("urn:ietf:params:jmap:submission") }
            return result
        case .outlook:
            var result = Self.graphBase
            if write || draft { result.insert("Mail.ReadWrite") }
            else if !selected.isDisjoint(with:["mail.body","mail.attachment"]) { result.insert("Mail.Read") }
            else if selected.contains("mail.list") { result.insert("Mail.ReadBasic") }
            if send { result.insert("Mail.Send") }
            return result
        case .gmail, .gmailagent:
            let prefix = "https://www.googleapis.com/auth/"
            var result: Set<String> = ["openid"]
            if draft || send { result.insert(prefix + "userinfo.email") }
            if self == .gmailagent {
                if selected.contains("mail.forward") { return result.union([prefix + "gmail.modify"]) }
                result.insert(prefix + "gmail.messages.readonly")
                if selected.contains("mail.organize") { result.insert(prefix + "gmail.messages.modify") }
                if write { result.insert(prefix + "gmail.messages.delete") }
                if draft { result.insert(prefix + "gmail.drafts") }
                if send { result.insert(prefix + "gmail.send") }
            } else {
                if write { return result.union([prefix + "gmail.modify"]) }
                if !selected.isDisjoint(with:["mail.list","mail.body","mail.attachment"]) { result.insert(prefix + "gmail.readonly") }
                if !selected.isDisjoint(with:["mail.folderRename","mail.folderDelete"]) { result.insert(prefix + "gmail.labels") }
                if draft { result.insert(prefix + "gmail.compose") }
            }
            return result
        }
    }
}

extension MailConsent {
    /// Shared Email skills can also target a non-Google connector. Only
    /// suppress cloud controls for the actual or required Gmail dependency.
    static func localSkill(_ entry: ComponentJSON, connector: ComponentJSON?) -> Bool {
        let required = entry.strings("requires")
        return required.contains("connector:gmailagent") || required.contains("connector:gmail") ||
            connector.flatMap { Self(rawValue:$0.text("entry")) }?.google == true
    }

    /// The human Gmail route cannot inherit a model, widget, automation
    /// or script operation just because a connector reused a familiar ID.
    func humanOperations(_ connector: ComponentJSON?, account: ComponentJSON) -> Set<String> {
        guard self == .gmail, matches(account), matches(ComponentAccountDraft.declarations(connector)) else { return [] }
        let grants = Set(account.strings("scopes"))
        guard grants.isSubset(of:scopes) else { return [] }
        return Set((connector?.items("operations") ?? []).compactMap { row in
            guard row.strings("availability") == ["view"], let execution = row["execution"],
                  execution.text("adapter") == "host", execution["version"]?.intValue == 1 else { return nil }
            let id = row.fieldID
            switch execution.text("capability") {
            case "file":
                guard grants.contains("mail.attachment"), row["connection"] == nil, row.strings("resources") == ["attachments"],
                      (id == "filelist" && execution.text("action") == "list") ||
                      (id == "fileinspect" && execution.text("action") == "read") else { return nil }
            case "account":
                guard id == "status", row.text("connection") == rawValue, execution.text("action") == "status" else { return nil }
            case "service":
                if MailWidgetCounter.isService(row,provider:rawValue,action:"read",caller:"view"),
                   ["identities","reconcile"].contains(id) {
                    guard grants.contains("mail.send") else { return nil }
                } else {
                    guard let permission = viewPermission(row), grants.contains(permission) else { return nil }
                }
                if ["send","reconcile"].contains(id), !grants.contains("mail.draft") { return nil }
            default: return nil
            }
            return id
        })
    }
}
