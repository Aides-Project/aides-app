import AidesCore
import Foundation

/// Decide which reads to schedule. The host still checks ownership, purpose,
/// expiry and the current dataset version on every invocation.
struct KnowledgeBookmarks {
    private let connector: ComponentJSON
    private let definition: ComponentJSON
    private let entry: String
    private let detail: String
    private let searches: Set<String>

    @MainActor
    init?(_ client: ComponentClient, page: ComponentJSON) {
        let entry = page.text("entry")
        guard ["wikipedia", "wikidata", "met"].contains(entry),
              let package = client.installations.first(where: { $0["id"] == page["installation"] }),
              !package.flag("invalid"), !package.flag("incompatible"),
              let connector = client.bindings.first(where: { $0["id"] == page["connector"] }),
              connector.text("entry") == entry, connector["connection"] == nil,
              let definition = package["connectors"]?[entry] else { return nil }
        switch (package["manifest"]?.fieldID, entry) {
        case ("encyclopedia", "wikipedia"): detail = "article"; searches = ["search"]
        case ("encyclopedia", "wikidata"): detail = "getentity"; searches = ["searchentities"]
        case ("art", "met"): detail = "object"; searches = ["departments", "search"]
        default: return nil
        }
        self.entry = entry
        self.connector = connector
        self.definition = definition
    }

    func isLookup(_ op: ComponentJSON) -> Bool {
        guard op.fieldID == detail || searches.contains(op.fieldID),
              connector.strings("operations").contains(op.fieldID),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              connector["resourcePurposes"] == nil,
              op["connection"] == nil, op.strings("availability") == ["view"],
              Set(op.strings("effects")) == ["read", "outbound"],
              let execution = op["execution"], execution.text("adapter") == "host",
              execution["version"]?.intValue == 1, execution.text("capability") == "service",
              execution.text("action") == "read", execution["profile"]?.fieldID == entry else { return false }
        return true
    }

    @MainActor
    func sources(_ page: ComponentPage, client: ComponentClient, binding: ComponentJSON) -> Set<String> {
        let allowed = binding.flag("enabled") && client.bindings.contains(binding)
            && !client.pagePresentation(binding).needsReview && canReadBookmarks(client)
        return Set(page.sources.compactMap { source in
            source.text("operation") == "saved" && !allowed ? nil : source.fieldID
        })
    }

    @MainActor
    private func canReadBookmarks(_ client: ComponentClient) -> Bool {
        let operations = definition.items("operations")
        guard connector.strings("dataPurposes").contains("storage"),
              connector.strings("operations").contains("saved"),
              let lookup = operations.first(where: { $0.fieldID == detail }), isLookup(lookup),
              let saved = operations.first(where: { $0.fieldID == "saved" }),
              saved["connection"] == nil, saved.strings("effects") == ["read"],
              Set(saved.strings("availability")) == ["view", "widget"],
              let execution = saved["execution"], execution.text("adapter") == "storage",
              execution.text("action") == "list", execution.text("slot") == entry,
              execution.text("collection") == "bookmarks",
              let spec = definition.items("datasets").first(where: { $0.fieldID == entry }),
              let collection = spec.items("collections").first(where: { $0.fieldID == "bookmarks" }) else { return false }

        let id: String
        if let slots = connector["slots"] {
            guard let grant = slots[entry], grant.strings("permissions").contains("read") else { return false }
            if grant.strings("permissions").contains("manage") {
                guard grant["fields"] == nil else { return false }
            } else {
                guard let fields = grant["fields"]?.strings("bookmarks"), !fields.isEmpty,
                      Set(fields).isSuperset(of: collection["schema"]?.strings("required") ?? []) else { return false }
            }
            id = grant.text("dataset")
        } else {
            // Only bindings without slots may use a legacy dataset grant.
            id = connector.text("dataset")
        }
        guard UUID(uuidString: id) != nil else { return false }
        // Project catalogs omit the Area's dataset inventory by design.
        if client.project != nil { return true }
        guard let dataset = client.datasets.first(where: { $0.fieldID == id }) else { return false }
        return !dataset.flag("quarantined") && dataset["manager"] == connector["installation"]
            && dataset["definition"] == spec
    }
}
