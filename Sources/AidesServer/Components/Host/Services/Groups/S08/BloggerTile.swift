import AidesCore
import Foundation

/// A short-lived, non-Codable continuation of an approved queue action. No
/// provider response, credential or post data is retained in the projection.
struct BloggerTile: Sendable {
    struct Counts: Sendable {
        let blog: String
        let drafts, scheduled: Int
        let partial: Bool
        let asOf: Date

        init?(_ data: CJ, resource: String, now: Date = .now) {
            guard data.objectValue?.count == 6, data["source"] == .string("blogger"),
                  BloggerIntent.validID(resource), data["resource"] == .string(resource),
                  let status = data["status"]?.stringValue, ["ok", "partial"].contains(status),
                  let drafts = data["drafts"]?.intValue, (0...200).contains(drafts),
                  let scheduled = data["scheduled"]?.intValue, (0...200).contains(scheduled),
                  let text = data["asOf"]?.stringValue, let date = try? Date(text, strategy: .iso8601),
                  date.ISO8601Format() == text, (0..<300).contains(now.timeIntervalSince(date))
            else { return nil }
            self.blog = resource
            self.drafts = drafts
            self.scheduled = scheduled
            self.partial = status == "partial"
            self.asOf = date
        }

        var data: CJ {
            .object(["source": .string("blogger"), "resource": .string(blog), "drafts": .int(drafts),
                     "scheduled": .int(scheduled), "status": .string(partial ? "partial" : "ok"),
                     "asOf": .string(asOf.ISO8601Format())])
        }
    }

    let counts: Counts
    let display: ServiceDisplayUse
    let origin: UUID
    let accountPin: String
    let expires: Date

    static func permits(_ payload: CJ, page: ComponentBinding, definition: CJ?, settings: CJ?,
                        operation: String) -> Bool {
        guard page.entry == "blogger", payload["chatGesture"] == nil, payload["selectionSource"] == nil,
              payload["selectionGrant"] == nil, payload["source"] == .string(operation),
              payload["operation"] == .string(operation), let definition else { return false }
        if page.kind == .view {
            return payload["readOnly"] == .bool(false) &&
                definition["actions"]?.list.contains(where: {
                    $0["id"] == .string(operation) && $0["operation"] == .string(operation)
                }) == true
        }
        guard page.kind == .widget, page.projects.isEmpty, payload["project"] == nil,
              operation == "queue", payload["readOnly"] == .bool(true),
              definition["refresh"] == nil, definition["target"] == .string("blogger"),
              definition["dataSources"]?.list.count == 1, let source = definition["dataSources"]?.list.first,
              source["id"] == .string("queue"), source["operation"] == .string("queue"),
              source["input"] == .object(["resource": .string("$state.resource")]),
              let blog = settings?["configuration"]?["resource"]?.stringValue, BloggerIntent.validID(blog)
        else { return false }
        return payload["input"] == .object(["resource": .string(blog)])
    }

    static func accountPin(binding: UUID, in state: ServerState) throws -> String {
        guard let id = state.components.settings[binding]?["connection"]?.uuid,
              let account = state.components.connections[id] else { throw ComponentAdapterError.denied }
        // Pin both credential identity/generation and the independent pause lease.
        return try TaskBasis.fingerprint([id.uuidString, state.connectionLease(id).uuidString,
                                          TaskBasis.fingerprint(account)])
    }

    func valid(_ id: UUID, in state: ServerState, now: Date = .now) -> Bool {
        guard counts.asOf <= now, expires > now, let row = state.components.receipts[id],
              row["status"] == .string("ok"), row["source"] == .string("view"), row["serviceView"] == .bool(true),
              row["operation"] == .string("queue"), row["project"] == nil, row["chatGesture"] == nil,
              row["device"] == .id(origin), let approver = row["approver"]?.uuid,
              (try? state.requirePairedDevice(origin)) != nil, (try? state.requirePairedDevice(approver)) != nil,
              let pageID = row["page"]?.uuid, let page = try? state.activeBinding(pageID),
              page.kind == .view, page.entry == "blogger", page.projects.isEmpty,
              let binding = try? state.pageConnector(page), binding.entry == "blogger",
              row["binding"] == .id(binding.id), binding.id == display.bindingID,
              let pin = try? state.pageGrant(page, binding), row["pageGrant"] == .string(pin),
              (try? Self.accountPin(binding: binding.id, in: state)) == accountPin,
              display.valid(in: state) else { return false }
        return true
    }

    static func scheduleExpiry(_ id: UUID, in store: StateStore<ServerState>) {
        Task { [weak store] in
            guard let expiry = await store?.snapshot().context.bloggerTiles[id]?.expires else { return }
            do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow))) } catch { return }
            guard let store, await store.snapshot().context.bloggerTiles[id] != nil else { return }
            try? await store.update { state in
                if state.context.bloggerTiles[id]?.expires == expiry { state.context.bloggerTiles[id] = nil }
            }
        }
    }
}

extension ServerState {
    mutating func pruneBloggerTiles() {
        for (id, tile) in context.bloggerTiles where !tile.valid(id, in: self) {
            context.bloggerTiles[id] = nil
        }
    }

    mutating func offerBloggerTile(_ data: CJ, id: UUID, display: ServiceDisplayUse) {
        guard display.operation["execution"]?["profile"]?["id"] == .string("blogger"),
              display.operation["id"] == .string("queue"), let resource = display.resource,
              let counts = BloggerTile.Counts(data, resource: resource),
              let row = components.receipts[id], let origin = row["device"]?.uuid, let page = row["page"]?.uuid,
              let pin = try? BloggerTile.accountPin(binding: display.bindingID, in: self) else { return }
        var expires = min(counts.asOf.addingTimeInterval(300), display.grant.expiresAt)
        if let seconds = components.settings[page]?["expires"]?.intValue {
            expires = min(expires, Date(timeIntervalSince1970: Double(seconds)))
        }
        let tile = BloggerTile(counts: counts, display: display, origin: origin, accountPin: pin, expires: expires)
        guard tile.valid(id, in: self) else { return }
        for (key, existing) in context.bloggerTiles where existing.origin == origin &&
            existing.display.bindingID == display.bindingID && existing.counts.blog == resource {
            guard existing.counts.asOf <= counts.asOf else { return }
            context.bloggerTiles[key] = nil
        }
        if context.bloggerTiles.count >= 32,
           let oldest = context.bloggerTiles.min(by: { $0.value.expires < $1.value.expires }) {
            context.bloggerTiles[oldest.key] = nil
        }
        context.bloggerTiles[id] = tile
    }

    func bloggerTile(device: UUID, binding: UUID, resource: String, operation: CJ) throws -> BloggerTile {
        guard let entry = context.bloggerTiles.first(where: { _, tile in
            tile.origin == device && tile.display.bindingID == binding && tile.counts.blog == resource &&
                tile.display.operation == operation
        }), entry.value.valid(entry.key, in: self) else { throw ComponentAdapterError.unavailable }
        return entry.value
    }
}
