import AidesCore
import Foundation

extension MailStorage {
    /// A local SMTP reply can depend on an independent receiving grant.
    /// Only a paired, sealed IMAP origin has this form.
    static func originalPage(_ source: String?) -> UUID? {
        guard let source, source.hasPrefix("imap1.") else { return nil }
        let parts = source.split(separator: ".", maxSplits: 3)
        guard parts.count == 4 else { return nil }
        return UUID(uuidString:String(parts[1]))
    }
}

extension ServerState {
    /// Backfill old scopes while their original grants are still available.
    /// Never assign an unprovable historical draft to a same-name connection.
    mutating func indexLegacyMailScopes() {
        guard var mail = components.mail else { return }
        var unknown = Set(mail.drafts.values.map(\.scope))
        unknown.formUnion(mail.remote.values.map(\.scope))
        unknown.formUnion(mail.submissions.values.map(\.scope))
        if let indexed = mail.owners { unknown.subtract(indexed.keys) }
        guard !unknown.isEmpty else { return }
        for binding in bindings ?? [] where binding.kind == .connector {
            guard let account = mailPrincipal(binding),
                  let scope = try? MailStorage.scope(account,binding:binding),
                  unknown.remove(scope) != nil else { continue }
            mail.associate(scope,with:.init(account,binding:binding))
        }
        components.mail = mail
    }

    fileprivate func mailPrincipal(_ binding: ComponentBinding) -> HostAccount? {
        guard let id = components.settings[binding.id]?["connection"]?.uuid,
              let row = components.connections[id], let account = try? HostAccount.decode(row),
              account.workspace == workspaceID, account.id == id, account.entry == binding.entry,
              account.installation.uuidString == binding.component else { return nil }
        return account
    }

    /// The caller authorizes the connection set and verifies the impact again
    /// in the same workspace transaction that retires the grants.
    func accountCleanupImpact(_ ids: Set<UUID>, removing: Bool) throws -> CJ {
        try AccountContent(in:self,connections:ids).impact(in:self,removing:removing)
    }

    mutating func purgeAccountContent(_ ids: Set<UUID>, removing: Bool) throws {
        // Both operations purge all grant-bound content. Only permanent
        // removal additionally discards the recovery links and configuration,
        // handled by the retirement transaction after credential invalidation.
        purgeConnectionContent(ids)
    }

    mutating func clearConnectionTickets(_ connections: Set<UUID>) {
        guard !connections.isEmpty else { return }
        AccountContent(in:self,connections:connections,ticketsOnly:true).eraseTickets(in:&self)
    }

    mutating func purgeConnectionContent(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        AccountContent(in:self,connections:ids).erase(in:&self)
    }

    mutating func purgeDetachedContent(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        AccountContent(in:self,detached:ids).erase(in:&self)
    }
}

/// Derived from a single workspace snapshot. Never touches independent
/// datasets, exported files, notes, chats, memories or third-party originals.
private struct AccountContent {
    let connections: Set<UUID>
    var bindings = Set<UUID>()
    var rules = Set<UUID>()
    var tickets = Set<UUID>()
    var choices = Set<UUID>()
    var scopes = Set<String>()
    var drafts = Set<UUID>()
    var references = Set<String>()
    var submissions = Set<UUID>()

    init(in state: ServerState, connections: Set<UUID> = [], detached: Set<UUID> = [], ticketsOnly: Bool = false) {
        self.connections = connections
        let workspace = state.components
        for binding in state.bindings ?? [] where binding.kind == .connector {
            guard let id = workspace.settings[binding.id]?["connection"]?.uuid,
                  connections.contains(id) || detached.contains(binding.id) else { continue }
            bindings.insert(binding.id)
            if !ticketsOnly, workspace.mail != nil, let account = state.mailPrincipal(binding),
               let scope = try? MailStorage.scope(account,binding:binding) {
                scopes.insert(scope)
            }
        }
        // Only the paired IMAP-to-SMTP protocol may introduce a second
        // grant. Never infer ownership from arbitrary strings in other
        // providers' payloads, even if they resemble an old reply token.
        var sources = [UUID:ComponentBinding]()
        var receivers = [UUID:ComponentBinding]()
        var senders = [UUID:ComponentBinding]()
        var legacySenders = [String:UUID]()
        for binding in state.bindings ?? [] {
            if binding.kind == .connector, bindings.contains(binding.id), ["imap","icloud"].contains(binding.entry) {
                receivers[binding.id] = binding
            }
            if binding.kind == .connector, ["smtp","icloudsmtp"].contains(binding.entry),
               let account = state.mailPrincipal(binding), account.declaration == binding.entry {
                senders[binding.id] = binding
                if !ticketsOnly, let scope = try? MailStorage.scope(account,binding:binding) {
                    legacySenders[scope] = binding.id
                }
            }
        }
        for page in state.bindings ?? [] where page.kind == .view {
            if let id = workspace.settings[page.id]?["connector"]?.uuid { sources[page.id] = receivers[id] }
        }
        func replyToSource(_ source: String?, from id: UUID?) -> Bool {
            guard let id, let sender = senders[id],
                  let page = MailStorage.originalPage(source), let original = sources[page] else { return false }
            return original.component == sender.component && original.area == sender.area &&
                original.entry == (sender.entry == "smtp" ? "imap" : "icloud")
        }
        for (id, raw) in workspace.rules where raw["binding"]?.uuid.map(bindings.contains) == true {
            rules.insert(id)
        }
        for (id, row) in workspace.receipts {
            if row["binding"]?.uuid.map(bindings.contains) == true || row["rule"]?.uuid.map(rules.contains) == true ||
                replyToSource(row["payload"]?["input"]?["source"]?.stringValue,from:row["binding"]?.uuid) {
                tickets.insert(id)
            }
        }
        for (id, choice) in state.context.resourceChoices where
            choice.request["connection"]?.uuid.map(connections.contains) == true ||
            choice.request["binding"]?.uuid.map(bindings.contains) == true {
            choices.insert(id)
        }
        guard !ticketsOnly, let mail = workspace.mail else { return }
        for (scope, owner) in mail.owners ?? [:] where connections.contains(owner.connection) ||
            (detached.contains(owner.binding) && workspace.settings[owner.binding]?["connection"]?.uuid == owner.connection) {
            scopes.insert(scope)
        }
        // Gmail rows saved by older versions carry the local connection ID
        // even when their original binding has been deleted or replaced.
        func matches(_ scope: String) -> Bool {
            guard !scopes.contains(scope) else { return true }
            guard scope.hasPrefix("gmail/"), scope.count > 42,
                  let id = UUID(uuidString:String(scope.dropFirst(6).prefix(36))) else { return false }
            return connections.contains(id) && scope.hasPrefix("gmail/" + id.uuidString + "/")
        }
        for (id,row) in mail.drafts {
            let reply = row.original.map { source in
                connections.contains(source.connection) || (detached.contains(source.binding) &&
                    workspace.settings[source.binding]?["connection"]?.uuid == source.connection)
            } ?? replyToSource(row.fields["source"],from:legacySenders[row.scope])
            if matches(row.scope) || reply { drafts.insert(id) }
        }
        for (id,row) in mail.remote where matches(row.scope) { references.insert(id) }
        for (id,row) in mail.submissions where matches(row.scope) { submissions.insert(id) }
    }

    private func restricted(_ settings: CJ, in state: ServerState) -> Bool {
        guard let id = settings["connection"]?.uuid,
              let account = state.components.connections[id] ?? state.accounts.links[id]?.recovery?["row"],
              let declaration = account["declaration"]?.stringValue else { return false }
        return AccountRecovery.restrictedProfiles.contains(declaration)
    }

    func impact(in state: ServerState, removing: Bool) throws -> CJ {
        // A replacement with unchanged counts (e.g. an edited draft, or
        // another approval) must still invalidate the previous confirmation.
        var changes = [removing ? "remove" : "disconnect"]
        var reviews = 0, checkpoints = 0, selections = 0
        let data = state.components
        for binding in bindings {
            guard let settings = data.settings[binding], removing || restricted(settings,in:state),
                  settings["resources"]?.list.isEmpty == false || settings["configuration"]?.objectValue?.isEmpty == false ||
                  settings["fileGrants"]?.objectValue?.isEmpty == false || data.directories[binding] != nil else { continue }
            selections += 1
            changes.append("resources/" + binding.uuidString + "/" + (try TaskBasis.fingerprint(settings)))
        }
        for id in connections { changes.append("connection/" + id.uuidString) }
        for id in drafts {
            changes.append("draft/" + id.uuidString + "/" + (data.mail?.drafts[id]?.revision.uuidString ?? ""))
        }
        for key in references { changes.append("reference/" + key + "/" + (data.mail?.remote[key]?.digest ?? "")) }
        for id in submissions { changes.append("submission/" + id.uuidString + "/" + (try TaskBasis.fingerprint(data.mail?.submissions[id]))) }
        for id in rules {
            guard let row = data.rules[id] else { continue }
            if data.sync?[id] != nil || row["result"] != nil { checkpoints += 1 }
            let sync = data.sync?[id].map { LocalImport.digest($0) } ?? ""
            changes.append("rule/" + id.uuidString + "/" + sync + "/" + (try TaskBasis.fingerprint(row)))
        }
        for (id, grant) in state.context.copyApprovals where grant.involves(bindings) {
            guard let row = data.fileCopies?[id], row.seal == grant.seal else { continue }
            if row.status == .waiting { reviews += 1 }
            changes.append("copy/" + id.uuidString + "/" + row.status.rawValue)
        }
        for id in tickets {
            guard let row = data.receipts[id] else { continue }
            if row["status"] == .string("waiting") { reviews += 1 }
            changes.append("receipt/" + id.uuidString + "/" + (try TaskBasis.fingerprint(row)))
        }
        return .object(["drafts":.int(drafts.count),"remoteReferences":.int(references.count),
                        "submissions":.int(submissions.count),"checkpoints":.int(checkpoints),
                        "reviews":.int(reviews),"resourceSelections":.int(selections),
                        "revision":.string(try TaskBasis.fingerprint(changes.sorted()))])
    }

    func erase(in state: inout ServerState) {
        for scope in scopes { state.components.mail?.owners?[scope] = nil }
        for id in drafts { state.components.mail?.drafts[id] = nil }
        for key in references { state.components.mail?.remote[key] = nil }
        for id in submissions { state.components.mail?.submissions[id] = nil }
        for id in connections { state.components.syncThrottle?[id] = nil }
        for binding in bindings {
            guard let settings = state.components.settings[binding], restricted(settings,in:state),
                  let fields = settings.objectValue else { continue }
            // These grants require new selections. Keep only the link and
            // operation allowlist, never a provider file ID or derived index.
            state.components.settings[binding] = .object(fields.filter { ["connection","operations"].contains($0.key) })
            state.components.directories[binding] = nil
        }
        for id in rules {
            state.components.sync?[id] = nil
            guard var row = state.components.rules[id]?.objectValue else { continue }
            for key in ["result","lastRefresh","etag","resumes","syncIssue"] { row[key] = nil }
            state.components.rules[id] = .object(row)
        }
        eraseTickets(in:&state, retiring:true)
    }

    func eraseTickets(in state: inout ServerState, retiring: Bool = false) {
        state.context.driveChoices = state.context.driveChoices.filter { !connections.contains($0.value.connection) }
        state.context.fileLocationTickets.revoke(bindings)
        state.revokeCopyApprovals(bindings)
        for id in choices { state.context.resourceChoices[id] = nil }
        for (task, turn) in state.context.mail where bindings.contains(turn.binding) { state.discardMail(task) }
        for id in tickets {
            state.context.pageResults[id] = nil
            state.context.appleReviews[id] = nil
            state.context.modelApprovals[id] = nil
            guard var row = state.components.receipts[id]?.objectValue else { continue }
            if row["status"] == .string("excerpt") {
                state.components.receipts[id] = nil
                continue
            }
            // Changing dispatching to unknown also fences late writebacks.
            // Keep the idempotency commitment, never replay a possible effect.
            if row["status"] == .string("waiting") { row["status"] = .string("denied") }
            if row["status"] == .string("dispatching") { row["status"] = .string("unknown") }
            for key in ["payload","review","summary","approved","preview","evidence"] { row[key] = nil }
            if retiring, let binding = row["binding"]?.uuid, bindings.contains(binding),
               let settings = state.components.settings[binding], restricted(settings,in:state) {
                // A saved attachment is now the user's file. Discard our copy
                // of its name, fingerprint and disk proof, not the file itself.
                row["resultDigest"] = nil
                row["hostGrant"] = nil
                if let journal = row["fileJournal"] {
                    row["fileJournal"] = DriveUse.saveJournal(journal["items"]?.list ?? [])
                }
            }
            state.components.receipts[id] = .object(row)
        }
    }
}
