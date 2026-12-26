import AidesCore
import Foundation

extension ComponentJSON {
    /// Stable entry IDs disambiguate translated labels and accounts with the
    /// same name. Never infer shared credentials from the displayed name.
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
            if id == "feishu" { return label + " · " + ccText("Mainland China", "中国大陆") }
            if id == "lark" { return label + " · " + ccText("International", "国际版") }
        }
        guard serviceEntries.count > 1, label.lowercased() != id else { return label }
        return label + " · " + id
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
