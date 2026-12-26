import AidesCore
import Foundation

/// Only a digest of the fields actually returned by the approved detail action.
/// The client cannot substitute a search result, body, image or different citation.
struct KnowledgeFavoriteOffer: Sendable {
    let display: ServiceDisplayUse
    let digest: String
    let expires: Date
}

enum KnowledgeFavorites {
    static func detail(_ entry: String, package: InstalledComponent) -> String? {
        switch (package.manifest.id, entry) {
        case ("encyclopedia", "wikipedia"): "article"
        case ("encyclopedia", "wikidata"): "getentity"
        case ("art", "met"): "object"
        default: nil
        }
    }

    static func handles(_ operation: CJ, binding: ComponentBinding, state: ServerState) -> Bool {
        guard operation["execution"]?["adapter"] == .string("storage"),
              let package = state.installed?[binding.component] else { return false }
        return detail(binding.entry, package: package) != nil
    }

    static func catalog(_ op: CJ, entry: String, package: InstalledComponent) -> Set<DataPurpose>? {
        guard detail(entry, package: package) != nil, let execution = op["execution"],
              execution["adapter"] == .string("storage") else { return nil }
        guard op["connection"] == nil, execution["slot"] == .string(entry),
              execution["collection"] == .string("bookmarks"),
              let callers = op["availability"]?.strings else { return [] }
        switch (op["id"]?.text, execution["action"]?.text, op["effects"]?.strings) {
        case ("saved", "list", ["read"]) where Set(callers) == ["view", "widget"]: return [.display]
        case ("save", "commit", ["create"]) where callers == ["view"]: return [.display, .storage]
        case ("remove", "delete", ["delete"]) where callers == ["view"]: return [.display]
        default: return []
        }
    }

    /// A request to display a detail never receives storage. This separate,
    /// narrowly reviewed local operation rechecks that detail's entire live
    /// display grant and independently intersects the storage policy.
    static func grant(_ operation: CJ, binding: ComponentBinding, state: ServerState) throws -> DataPurposeGrant {
        let access = try authorization(operation, binding: binding, state: state)
        return operation["id"] == .string("save") ? access : access.restricted(to: [.display])
    }

    static func canRetain(_ read: CJ, binding: ComponentBinding, state: ServerState) throws -> Bool {
        let grant = try authorization(read, binding: binding, state: state)
        return grant.permits(.storage, current: grant.sources)
    }

    private static func authorization(_ operation: CJ, binding: ComponentBinding,
                                      state: ServerState) throws -> DataPurposeGrant {
        let denied = ComponentAdapterError.denied
        guard let package = state.installed?[binding.component],
              let name = detail(binding.entry, package: package),
              let uses = catalog(operation, entry: binding.entry, package: package), !uses.isEmpty,
              let operations = package.definition(binding)?["operations"]?.list, operations.contains(operation),
              let settings = state.components.settings[binding.id], settings["connection"] == nil,
              let action = operation["id"]?.stringValue, settings["operations"]?.strings.contains(action) == true,
              settings["operations"]?.strings.contains("saved") == true,
              let op = operations.first(where: { $0["id"] == .string(name) }),
              op["execution"]?["adapter"] == .string("host"),
              op["execution"]?["capability"] == .string("service"),
              op["execution"]?["profile"]?["id"] == .string(binding.entry),
              op["availability"]?.strings == ["view"], op["connection"] == nil,
              let source = try DataPurposePolicy.grant(for: op, binding: binding, state: state),
              source.permits(.display, current: source.sources), let execution = operation["execution"]
        else { throw denied }
        let consent = try DataPurposeConsent(settings)
        let allowed = DataPurposePolicy.sensitivity(for: binding.entry)
        let set = try state.grantedDataset(binding, execution: execution)
        guard set.manager?.uuidString == binding.component, set.source == set.manager,
              set.definition["id"] == .string(binding.entry),
              set.favoriteBinding == binding.id || (set.favoriteBinding == nil && set.records.values.allSatisfy(\.isEmpty)),
              ServerState.datasetIDs(settings) == [set.id] else { throw denied }
        var pins = source.sources.sorted() + [try TaskBasis.fingerprint(operation), set.id.uuidString,
                                              try TaskBasis.fingerprint(set.definition)]
        if action == "saved" { pins.append(String(set.revision)) }
        let grant = DataPurposeGrant(source: try TaskBasis.fingerprint(pins), expiresAt: source.expiresAt,
            platform: [.display, .storage], user: consent.user, resource: consent.ceiling(for: []),
            selection: [.display, .storage], sensitivity: allowed)
        guard uses.isSubset(of: grant.allowed), action == "saved" || grant.allowed.contains(.storage) else { throw denied }
        return grant
    }

    static func metadata(_ result: CJ, entry: String) -> CJ? {
        guard result["source"] == .string(entry),
              result["status"] == .string("ok") || (entry == "wikidata" && result["status"] == .string("partial"))
        else { return nil }
        var row = [String:CJ]()
        for (key, field) in ["source":"source", "language":"language", "fetched":"fetched",
                             "title":"favoriteTitle", "objectID":"favoriteID", "revision":"favoriteRevision",
                             "permalink":"favoriteURL", "citation":"favoriteCitation"] {
            guard let text = result[field]?.stringValue, !text.isEmpty else { return nil }
            row[key] = .string(text)
        }
        return .object(row)
    }
}

extension ServerState {
    mutating func offerKnowledgeFavorite(_ result: CJ, id: UUID, display: ServiceDisplayUse) {
        guard let entry = display.operation["execution"]?["profile"]?["id"]?.stringValue,
              ["wikipedia","wikidata","met"].contains(entry),
              let binding = try? activeBinding(display.bindingID), binding.entry == entry,
              let package = installed?[binding.component], let name = KnowledgeFavorites.detail(entry, package: package),
              display.operation["id"] == .string(name), display.valid(in: self),
              let receipt = components.receipts[id], receipt["status"] == .string("ok"),
              receipt["source"] == .string("view"), receipt["serviceView"] == .bool(true),
              receipt["binding"] == .id(binding.id), receipt["operation"] == .string(name),
              receipt["chatGesture"] == nil, receipt["pageGrant"] != nil,
              let save = package.definition(binding)?["operations"]?.list.first(where: { $0["id"] == .string("save") }),
              let grant = try? KnowledgeFavorites.grant(save, binding: binding, state: self),
              let row = KnowledgeFavorites.metadata(result, entry: entry),
              let digest = try? TaskBasis.fingerprint(row) else { return }
        context.knowledgeFavorites = context.knowledgeFavorites.filter { $0.value.expires > .now }
        if context.knowledgeFavorites.count >= 32,
           let oldest = context.knowledgeFavorites.min(by: { $0.value.expires < $1.value.expires }) {
            context.knowledgeFavorites[oldest.key] = nil
        }
        context.knowledgeFavorites[id] = KnowledgeFavoriteOffer(display: display, digest: digest,
            expires: min(.now.addingTimeInterval(300), grant.expiresAt, display.grant.expiresAt))
    }

    func knowledgeOffer(for payload: CJ, device: UUID, binding: ComponentBinding) throws -> UUID {
        guard let records = payload["input"]?["records"]?.arrayValue, records.count == 1,
              var row = records[0].objectValue, row.removeValue(forKey:"id")?.uuid != nil,
              row["source"] == .string(binding.entry) else { throw ComponentAdapterError.denied }
        let digest = try TaskBasis.fingerprint(CJ.object(row))
        for (key, offer) in context.knowledgeFavorites where offer.digest == digest &&
            offer.expires > .now && offer.display.bindingID == binding.id && offer.display.valid(in: self) {
            guard let receipt = try? pageReceipt(key, payload: payload, device: device),
                  receipt["device"] == .id(device), receipt["status"] == .string("ok"),
                  receipt["binding"] == .id(binding.id), receipt["serviceView"] == .bool(true),
                  receipt["operation"] == offer.display.operation["id"],
                  let actor = receipt["approver"]?.uuid, (try? requirePairedDevice(actor)) != nil,
                  actor == device || context.pageResults[key] == nil else { continue }
            return key
        }
        throw ComponentAdapterError.denied
    }

    /// Only host-marked derived rows are ours to erase. Never touch imported
    /// datasets, even if their schema matches one of these connectors.
    mutating func pruneKnowledgeFavorites() {
        for (id, offer) in context.knowledgeFavorites where offer.expires <= .now ||
            components.receipts[id] == nil || !offer.display.valid(in: self) {
            context.knowledgeFavorites[id] = nil
        }
        for (id, var set) in components.datasets {
            guard let owner = set.favoriteBinding else { continue }
            if let binding = try? activeBinding(owner), binding.area == set.area,
               Self.datasetIDs(components.settings[owner]) == [id],
               let operations = installed?[binding.component]?.definition(binding)?["operations"]?.list,
               let read = operations.first(where: { $0["id"] == .string("saved") }),
               (try? KnowledgeFavorites.canRetain(read, binding: binding, state: self)) == true { continue }
            set.records = [:]
            set.favoriteBinding = nil
            if set.revision < Int.max { set.revision += 1 }
            components.datasets[id] = set
            contextRevision = (contextRevision ?? 0) + 1
        }
    }
}

extension ComponentDataset {
    func permitsFavoriteAccess(_ binding: ComponentBinding, execution: CJ) -> Bool {
        guard let favoriteBinding else { return true }
        return favoriteBinding == binding.id && manager?.uuidString == binding.component && manager == source &&
            execution["adapter"] == .string("storage") && execution["slot"] == .string(binding.entry) &&
            execution["collection"] == .string("bookmarks") &&
            ["list","commit","delete"].contains(execution["action"]?.text ?? "")
    }
}
