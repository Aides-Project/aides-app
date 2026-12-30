import AidesCore
import Foundation

/// The selection is a package instance. Display names and short manifest IDs
/// can match across forks and never identify an editor.
struct ComponentDetailSelection: Equatable {
    let installation: String
    let generation: String?

    init?(installation: String?, target: ComponentSetupTarget?) {
        guard let id = installation ?? target?.id.uuidString, !id.isEmpty,
              target == nil || target?.id.uuidString == id else { return nil }
        self.installation = id
        generation = target?.generation.uuidString
    }

    static func canActivate(_ item: ComponentJSON) -> Bool {
        guard item.acceptsNewBindings else { return false }
        #if DEBUG
        if item.text("source") == "local" { return true }
        #endif
        return item.isOfficial
    }

    func resolve(_ rows: [ComponentJSON]) -> ComponentJSON? {
        let matches = rows.filter { $0.fieldID == installation }
        guard matches.count == 1, let match = matches.first, match.canJoinArea,
              generation == nil || match.text("generation") == generation else { return nil }
        return match
    }
}

/// Hold the exact revision the user started editing. The catalog may disappear
/// briefly while the subscription refreshes. Never substitute a different row
/// or silently advance a pending change to a newer revision.
@MainActor
struct ComponentBindingSession: Identifiable {
    let id = UUID()
    let revision: Int
    let workspace: ComponentJSON?
    let item: ComponentJSON
    let entry: ComponentJSON
    let draft: BindingDraft

    init?(client: ComponentClient, revision: Int, item: ComponentJSON, entry: ComponentJSON,
          kind: String, existing: ComponentJSON?) {
        guard let area = client.area, client.project == nil,
              client.revision == revision, let current = CenterAreaStatus.current(item, in: client),
              current.acceptsNewBindings, client.isMember(current), client.canUseComponents(for: current),
              current["manifest"]?.items(kind + "s").contains(entry) == true else { return nil }
        if let existing {
            guard existing.text("installation") == item.fieldID, existing.text("entry") == entry.fieldID,
                  existing.text("kind") == kind, !existing.fieldID.isEmpty,
                  client.bindings.contains(existing) else { return nil }
            draft = BindingDraft(existing: existing)
        } else {
            var new = BindingDraft(area: area, installation: current.fieldID, kind: kind, entry: entry)
            if kind == "connector", client.supportsActivation, ComponentDetailSelection.canActivate(current),
               let definition = current["connectors"]?[entry.fieldID] {
                let siblings = client.bindings.filter {
                    $0.text("area") == area.uuidString && $0.text("installation") == current.fieldID &&
                    $0.text("kind") == kind && $0.text("entry") == entry.fieldID
                }
                let defaults = AdditionalSourceDefaults(definition: definition, entry: entry.fieldID,
                    projection: current["additionalSourceOperations"], siblings: siblings)
                new.sourceDefaults = defaults
                new.value = new.value.updating("operations", .array(defaults.requested.sorted().map(ComponentJSON.string)))
            }
            draft = new
        }
        self.revision = revision
        self.item = current
        self.entry = entry
        workspace = client.catalog?["workspaceID"]
    }

    func isVisible(in client: ComponentClient) -> Bool {
        guard client.area?.uuidString == draft.value.text("area"), client.project == nil,
              client.catalog?["workspaceID"] == workspace, client.areaEnabled,
              let current = CenterAreaStatus.current(item, in: client), current.acceptsNewBindings,
              client.isMember(current) else { return false }
        if draft.value["id"] == nil { return true }
        return client.bindings.contains { row in
            ["id", "kind", "entry", "installation"].allSatisfy { row[$0] == draft.value[$0] }
        }
    }
}

/// A selection belongs to this new draft. It is never copied from an existing
/// binding, exchanged for a ticket, or encoded as proof of account access.
struct AdditionalSourceDefaults {
    let requested: Set<String>

    init(definition: ComponentJSON, entry: String, projection: ComponentJSON?, siblings: [ComponentJSON]) {
        let candidates = Set(definition.items("operations").compactMap { op -> String? in
            let callers: Set<String> = ["view", "widget", "agent", "script", "automation"]
            guard !op.fieldID.isEmpty, !callers.isDisjoint(with: op.strings("availability")) else { return nil }
            return op.fieldID
        })
        if !siblings.isEmpty && !siblings.contains(where: {
            $0.flag("enabled") && $0["configuredEnabled"] != .bool(false) && $0.items("projects").isEmpty
        }) {
            requested = []
        } else if let projection {
            requested = candidates.intersection(projection.strings(entry))
        } else {
            // Early activation-v1 hosts already validated modern declarations.
            // Pre-activation hosts continue to use the opt-in manual editor.
            requested = candidates
        }
    }

    func selection(current: Set<String>, allowed: Set<String>?, switchedOff: Set<String>) -> Set<String> {
        let wanted = requested.union(current).subtracting(switchedOff)
        return allowed.map { wanted.intersection($0) } ?? wanted
    }
}

extension ComponentSettingsEntry {
    static func connection(_ id: UUID, in rows: [ComponentJSON], installation: String, entry: String) -> ComponentJSON? {
        let matches = rows.filter { $0.fieldID == id.uuidString }
        guard matches.count == 1, let row = matches.first,
              row.text("installation") == installation, row.text("entry") == entry else { return nil }
        return row
    }


    static func configuration(_ item: ComponentJSON, kind: String, entry: String) -> ComponentJSON? {
        if kind == "connector" { return item["connectors"]?[entry]?["configuration"] }
        if let schema = item["entryConfigurations"]?[kind + "." + entry] { return schema }
        // Older hosts sent one schema per ID. Never use an ambiguous schema.
        let kinds = ["skill", "view", "widget"].filter { type in
            item["manifest"]?.items(type + "s").contains { $0.fieldID == entry } == true
        }
        guard kinds == [kind] else { return nil }
        return item["pages"]?[entry]?["configuration"]
    }

    static func label(_ kind: String) -> String {
        switch kind {
        case "connector": L10n.text("Sources and actions")
        case "skill": L10n.text("Skills")
        case "view": L10n.text("Pages")
        default: L10n.text("Widgets")
        }
    }
}

/// Track the source as well as the allowed IDs. Switching between two accounts
/// with equal scopes still clears service-specific selections and credentials.
struct AdditionalSourceScope: Equatable {
    private let identity: [ComponentJSON?]
    private let operations: [ComponentJSON]
    private let pending: Set<String>
    private let gitHub: Bool
    let allowed: Set<String>

    init(connector: ComponentJSON, value: ComponentJSON, permitted: Set<String>?,
         hasAccount: Bool, hasDirectory: Bool, gitHub: Bool, files: ComponentSourceFileAccess? = nil) {
        self.gitHub = gitHub
        operations = connector.items("operations")
        let apple = !AppleSourceScope.operations(connector).isEmpty
        identity = [value["connection"], value["githubRepository"], value["slots"], value["dataset"],
                    apple ? nil : value["resources"], .bool(hasDirectory)]
        var allowed = Set(operations.map(\.fieldID))
        var pending = Set<String>()
        for op in operations {
            let id = op.fieldID
            if op["connection"] != nil && !hasAccount { pending.insert(id) }
            guard let execution = op["execution"] else { continue }
            let adapter = execution.text("adapter")
            if (["files", "cli"].contains(adapter) || (adapter == "mcp" && execution["program"] != nil) ||
                (adapter == "host" && execution.text("capability") == "command")) && !hasDirectory {
                pending.insert(id)
            }
            let capability = execution.text("capability")
            if adapter == "host", ["file","format"].contains(capability) ||
                (capability == "model" && !op.items("resources").isEmpty) || op.strings("resources").contains("attachments") {
                if files?.permits(op) != true { allowed.remove(id) }
            }
            guard adapter == "storage", value.text("dataset").isEmpty else { continue }
            let action = execution.text("action")
            let documents = action == "documents"
            let specs = documents ? connector.items("resources").filter { $0.text("type") == "documents" }
                                  : connector.items("datasets")
            guard let slot = execution["slot"]?.stringValue ?? (specs.count == 1 ? specs.first?.fieldID : nil),
                  let grant = value["slots"]?[slot], !grant.text("dataset").isEmpty else {
                pending.insert(id)
                continue
            }
            let required = documents ? "list" : (["commit","delete"].contains(action) ? "manage" : "read")
            if !grant.strings("permissions").contains(required) { allowed.remove(id) }
        }
        if let permitted { allowed.formIntersection(permitted) }
        self.allowed = allowed
        self.pending = pending
    }

    func withDependencies(_ selected: Set<String>) -> Set<String> {
        var result = selected.intersection(allowed)
        var before: Int
        repeat {
            before = result.count
            for op in operations where result.contains(op.fieldID) {
                guard let execution = op["execution"] else { continue }
                let reads = execution.strings("reads")
                let split = gitHub && op.fieldID == "inspect" && !reads.isEmpty
                let readable = split ? reads.contains(where: result.contains) : reads.allSatisfy(result.contains)
                if !readable || execution["proposes"]?.stringValue.map({ !result.contains($0) }) == true {
                    result.remove(op.fieldID)
                }
            }
        } while result.count != before
        return result
    }

    func canSave(_ selected: Set<String>) -> Bool {
        !selected.isEmpty && selected.isDisjoint(with: pending) && withDependencies(selected) == selected
    }
}
