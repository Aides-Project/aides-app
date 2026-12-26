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
        guard item.canJoinArea else { return false }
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
        guard let area = client.area, client.project == nil, client.areaEnabled, client.isMember(item),
              client.revision == revision, CenterAreaStatus.current(item, in: client) != nil,
              item.canJoinArea, item["manifest"]?.items(kind + "s").contains(entry) == true else { return nil }
        if let existing {
            guard existing.text("installation") == item.fieldID, existing.text("entry") == entry.fieldID,
                  existing.text("kind") == kind, !existing.fieldID.isEmpty,
                  client.bindings.contains(existing) else { return nil }
            draft = BindingDraft(existing: existing)
        } else {
            draft = BindingDraft(area: area, installation: item.fieldID, kind: kind, entry: entry)
        }
        self.revision = revision
        self.item = item
        self.entry = entry
        workspace = client.catalog?["workspaceID"]
    }

    func isVisible(in client: ComponentClient) -> Bool {
        guard client.area?.uuidString == draft.value.text("area"), client.project == nil,
              client.catalog?["workspaceID"] == workspace, client.areaEnabled,
              let current = CenterAreaStatus.current(item, in: client), current.canJoinArea,
              client.isMember(current) else { return false }
        if draft.value["id"] == nil { return true }
        return client.bindings.contains { row in
            ["id", "kind", "entry", "installation"].allSatisfy { row[$0] == draft.value[$0] }
        }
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
