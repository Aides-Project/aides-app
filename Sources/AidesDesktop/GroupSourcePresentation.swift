import AidesCore
import Foundation

extension ComponentJSON {
    /// Never infer shared credentials from a translated service name.
    var serviceEntries: Set<String> {
        Set((self["manifest"]?.items("connectors") ?? []).compactMap { entry in
            let id = entry.fieldID
            guard let connector = self["connectors"]?[id],
                  connector.items("operations").contains(where: {
                      $0["execution"]?.text("adapter") == "host" &&
                      $0["execution"]?["profile"]?.fieldID == id
                  }) else { return nil }
            return id
        })
    }

    func sourceTitle(_ entry: ComponentJSON) -> String {
        let id = entry.fieldID
        let definition = self["manifest"]?.items("connectors").first { $0.fieldID == id } ?? entry
        let label = displayName("connector", definition)
        guard serviceEntries.contains(id) else { return label }
        if self["manifest"]?.fieldID == "lark" {
            if id == "feishu" { return label + ccText(" (Mainland China)", "（中国大陆）") }
            if id == "lark" { return label + ccText(" (International)", "（国际版）") }
        }
        let duplicate = self["manifest"]?.items("connectors").contains {
            $0.fieldID != id && displayName("connector", $0) == label
        }
        return duplicate == true ? label + " (" + id + ")" : label
    }
}

/// Account discovery and choosing a particular source are separate decisions.
/// Host approval controls *new* sign-ins. It never cancels an existing grant or
/// makes an account mandatory for independent operations on the same connector.
struct ComponentSourceActions {
    let connections: [ComponentJSON]
    let connect: Bool
    let addSource: Bool
    private(set) var selectable = Set<String>()
    private(set) var needsVerification = false

    @MainActor init(item: ComponentJSON, entry: String, client: ComponentClient, canConnect: Bool) {
        guard let connector = item["connectors"]?[entry] else {
            connections = []
            connect = false
            addSource = false
            return
        }
        let declared = connector.items("connections")
        guard !declared.isEmpty else {
            connections = []
            connect = false
            addSource = true
            return
        }
        // A missing catalog or an ambiguous identity is not proof that the
        // user needs to sign in again. Never borrow a sibling installation.
        let rows = client.connections
        let counts = Dictionary(grouping: rows, by: { UUID(uuidString: $0.fieldID) })
        let declarations = Set(declared.map(\.fieldID))
        let matching = rows.filter {
            $0.text("installation") == item.fieldID && $0.text("entry") == entry
        }
        let scoped = matching.filter { row in
            guard let id = UUID(uuidString: row.fieldID), counts[id]?.count == 1 else { return false }
            return row["declaration"] == nil || declarations.contains(row.text("declaration"))
        }
        let current = client.installations.contains(item) && client.catalog?["connections"]?.arrayValue != nil
        needsVerification = !current || matching.count != scoped.count
        connections = current ? scoped : []
        connect = canConnect && scoped.isEmpty && !needsVerification
        let service = ServiceResourceSelection(connector: connector, entry: entry, installation: item.fieldID)
        let eligible = connections.filter {
            client.accountStatus($0.fieldID) == .active && (service?.accepts($0) ?? true)
        }
        selectable = Set(eligible.map(\.fieldID))
        addSource = !eligible.isEmpty || connector.items("operations").contains { $0["connection"] == nil }
    }
}

/// Skipping a connector and undoing it changes only the enabled override.
/// Keep the reviewed subset intact. A previously saved refusal requires a
/// fresh selection in permissions or the full binding editor.
enum GroupSourceChoice {
    static func canSkip(_ row: ComponentJSON, entries: Set<String>) -> Bool {
        row.text("kind") == "connector" && entries.count > 1 && entries.contains(row.text("entry")) &&
            !row.strings("selected").isEmpty && ["ready", "needsChoice"].contains(row.text("status")) &&
            row.text("reason") != "binding" && !row.flag("shouldDisable")
    }

    static func restoreScopes(_ connection: UUID, installation: String, entry: String, origin: String,
                              rows: [ComponentJSON], offered: [String]) -> [String] {
        let matches = rows.filter { $0.fieldID == connection.uuidString }
        guard matches.count == 1, let account = matches.first,
              account.text("installation") == installation, account.text("entry") == entry,
              account.text("declaration") == entry, account.text("origin") == origin,
              account.text("method") == "oauth",
              let previous = ReviewedAccountConsent.scopes(account["scopes"]) else { return [] }
        return previous.filter { offered.contains($0) }
    }
}
