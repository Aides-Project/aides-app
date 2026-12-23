import AidesCore
import Foundation

extension OperationGateway {
    func accountMetadata(_ request: CJ, state: ServerState, scope: OperationScope,
                         service: AidesService) async throws -> CJ {
        guard let device = scope.device, request["workspaceID"]?.uuid == scope.workspace else {
            throw ComponentAdapterError.conflict
        }
        let action = try request.field("action")
        if action == "accountReminders" {
            try request.fields("action workspaceID revision timeZone hostCapabilities", action)
            return try state.accountReminders(request, device: device)
        }
        guard let revision = request["revision"]?.intValue, revision == state.contextRevision else {
            throw ComponentAdapterError.conflict
        }
        return try await service.store.update { current in
            guard try policy.page(device, in: current) == scope, revision == current.contextRevision else {
                throw ComponentAdapterError.conflict
            }
            switch action {
            case "accountMetadata":
                try current.editContext(revision, device: device)
                try current.setAccountMetadata(request)
                return .object(["revision": .int(revision + 1)])
            case "claimAccountReminder":
                try request.fields("action workspaceID revision timeZone event permission hostCapabilities", action)
                guard request["permission"] == .string("authorized") else { throw ComponentAdapterError.denied }
                // Delivery receipts are private bookkeeping. They must not
                // invalidate an open editor or change any access decisions.
                return try current.claimAccountReminder(request, device: device)
            default: throw ComponentAdapterError.invalid
            }
        }
    }
}

extension ServerState {
    fileprivate mutating func setAccountMetadata(_ request: CJ) throws {
        try request.fields("action workspaceID revision account name category expectedExpiry reminderEnabled hostCapabilities",
                           "accountMetadata")
        let id = try request.identifier("account")
        guard var identity = accounts.identities[id], identity.id == id else { throw ComponentAdapterError.conflict }
        guard let name = AccountDisplayName.validated(try request.field("name")),
              let enabled = request["reminderEnabled"]?.boolValue else { throw ComponentAdapterError.invalid }
        let category = request["category"]?.stringValue.flatMap(AccountCategory.init(rawValue:))
        let day = request["expectedExpiry"]?.stringValue.flatMap(AccountExpiryDay.init)
        guard category != nil || request["category"] == .null, day != nil || request["expectedExpiry"] == .null else {
            throw ComponentAdapterError.invalid
        }
        identity.name = name
        identity.category = category
        identity.expectedExpiry = day?.value
        identity.reminderEnabled = enabled
        accounts.identities[id] = identity
    }

    /// Compute candidates only for the authenticated receiving device. This
    /// needs no provider access or grant, no vault reads and no timer writes.
    func accountReminders(_ request: CJ, device: UUID, now: Date = .now) throws -> CJ {
        try requirePairedDevice(device)
        guard let workspaceID, request["workspaceID"]?.uuid == workspaceID, let zone = TimeZone(identifier: try request.field("timeZone"))
        else { throw ComponentAdapterError.invalid }
        let today = AccountExpiryDay.day(now, in: zone)
        let eligible = Set(accounts.links.compactMap { id, link -> UUID? in
            guard !link.paused, link.status == .active, components.connections[id] != nil else { return nil }
            return link.account
        })
        var items = [CJ]()
        var subscribed = false
        for id in eligible {
            guard let account = accounts.identities[id], account.id == id, account.reminderEnabled, !account.paused,
                  let day = account.expectedExpiry.flatMap(AccountExpiryDay.init), day.value >= today else { continue }
            subscribed = true
            guard day.reminderDue(now: now, in: zone) else { continue }
            let event = try TaskBasis.fingerprint([workspaceID.uuidString, device.uuidString, id.uuidString, day.value])
            let claimed = account.reminder?[device.uuidString]?.strings.contains(event) == true
            items.append(.object(["account": .id(id), "event": .string(event), "claimed": .bool(claimed)]))
        }
        return .object(["workspaceID": .id(workspaceID), "revision": .int(contextRevision ?? 0),
                        "subscribed": .bool(subscribed), "items": .array(items)])
    }

    /// Recompute inside the transaction. A lost response can suppress a
    /// notification, but it cannot produce a second banner for that day.
    mutating func claimAccountReminder(_ request: CJ, device: UUID, now: Date = .now) throws -> CJ {
        let projection = try accountReminders(request, device: device, now: now)
        guard let item = projection["items"]?.list.first(where: { $0["event"] == request["event"] }),
              let id = item["account"]?.uuid, let event = item["event"], item["claimed"] == .bool(false)
        else { return .object(["confirmed": .bool(false)]) }
        let paired = Set(app.devices.map { $0.id.uuidString })
        var receipts = (accounts.identities[id]?.reminder?.objectValue ?? [:]).filter { paired.contains($0.key) }
        // More than the entire seven-day window including cross-zone date
        // changes. Toggling off or moving the date back cannot replay it.
        let previous = receipts[device.uuidString]?.list ?? []
        receipts[device.uuidString] = .array(Array(previous.suffix(11)) + [event])
        accounts.identities[id]?.reminder = .object(receipts)
        return .object(["confirmed": .bool(true), "event": event])
    }
}
