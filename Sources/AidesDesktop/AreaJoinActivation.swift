import AidesCore
import Foundation

/// Pins one click to the host, Area and installed generation that were shown.
/// A membership projection alone is not a receipt for this client's request.
@MainActor
struct AreaComponentActivation {
    private let session: ChatSession
    private let connection: Int
    private let host: ComponentJSON
    private let area: Area
    private let original: ComponentJSON
    private let workspace: Workspace
    let client: ComponentClient
    let target: ComponentSetupTarget
    let journal: ComponentActivationJournal

    init?(workspace: Workspace, area: Area, client: ComponentClient, item: ComponentJSON,
          store: UserDefaults? = nil) {
        guard let session = ChatSession(workspace), client.area == area.id, client.project == nil,
              let host = client.catalog?["workspaceID"],
              let target = ComponentSetupTarget(item, device: session.device, reset: session.reset,
                                                alternatives: client.installations) else { return nil }
        self.session = session
        self.connection = workspace.connectionRevision
        self.host = host
        self.area = area
        self.workspace = workspace
        self.client = client
        self.original = item
        self.target = target
        self.journal = .init(client: client, target: target, store: store ?? (workspace.isPreview ? nil : .standard))
    }

    private static var intent: ComponentJSON {
        .object(["timeZone": .string(TimeZone.current.identifier)])
    }

    nonisolated static func validMembers(_ item: ComponentJSON) -> Bool {
        guard let rows = item["memberAreas"]?.arrayValue else { return false }
        let ids = rows.compactMap { UUID(uuidString: $0.stringValue ?? "") }
        return ids.count == rows.count && Set(ids).count == rows.count &&
            zip(rows, ids).allSatisfy { $0.0 == .string($0.1.uuidString) }
    }

    static func canAdd(client: ComponentClient, item: ComponentJSON) -> Bool {
        client.revision != nil && CenterAreaStatus.current(item, in: client) == item &&
            UUID(uuidString: item.text("generation")) != nil &&
            item["manifest"]?["version"]?.stringValue?.isEmpty == false && !item.flag("upgradeClient") &&
            ComponentDetailSelection.canActivate(item) && validMembers(item) && !client.isMember(item) &&
            client.permitsActivation(item, intent: intent)
    }

    var current: ComponentJSON? {
        guard session == ChatSession(workspace), connection == workspace.connectionRevision,
              target.valid(in: workspace), workspace.state.areas.contains(where: { $0.id == area.id && $0.name == area.name }),
              client.catalog?["workspaceID"] == host, client.area == area.id,
              workspace.currentWorkspaceID.map({ $0.uuidString == host.stringValue }) ?? true,
              client.supportsActivation, client.revision != nil,
              let item = CenterAreaStatus.current(original, in: client), target.matches(item),
              Self.validMembers(item), client.canUseComponents(for: item) else { return nil }
        return item
    }

    static func hasPending(workspace: Workspace, client: ComponentClient, item: ComponentJSON) -> Bool {
        // This runs while drawing the whole gallery. The receipt key needs
        // neither disambiguated names nor a copy of the other installations.
        guard !workspace.isPreview, let session = ChatSession(workspace),
              let target = ComponentSetupTarget(item, device: session.device, reset: session.reset) else { return false }
        return ComponentActivationJournal(client: client, target: target, store: .standard).hasPending
    }

    static func recover(workspace: Workspace, area: Area, client: ComponentClient, item: ComponentJSON) async throws -> Bool {
        guard let action = Self(workspace: workspace, area: area, client: client, item: item)
        else { throw ComponentActivationError.changed }
        return try await action.reconcile()
    }

    static func add(workspace: Workspace, area: Area, client: ComponentClient, item: ComponentJSON) async throws -> Bool {
        guard let action = Self(workspace: workspace, area: area, client: client, item: item)
        else { throw ComponentActivationError.changed }
        return try await action.perform()
    }

    static func message(_ error: Error) -> String {
        if case ComponentActivationError.upgrade = error { return ComponentClient.hostUpdateHint }
        return ComponentActivationError.message(error)
    }

    /// Called only after commit/recovery validated the request ID, scope,
    /// bindings and datasets against the freshly read catalog.
    func verified(_ receipt: ComponentJSON, for target: ComponentSetupTarget) -> Bool {
        guard self.target == target, let item = current, client.isMember(item),
              receipt["activationVersion"] == .number(1), UUID(uuidString: receipt.text("requestID")) != nil,
              receipt["workspaceID"] == host, receipt["area"] == .string(area.id.uuidString),
              receipt["installation"] == item["id"], receipt["generation"] == item["generation"],
              let revision = receipt["revision"]?.intValue, let latest = client.revision,
              latest >= revision else { return false }
        return true
    }

    func reconcile() async throws -> Bool {
        guard journal.hasPending else { return false }
        guard !client.busy, current != nil else { throw ComponentActivationError.unknown }
        guard let receipt = try await journal.recover(client, target: target), verified(receipt, for: target)
        else { throw ComponentActivationError.unverified }
        return true
    }

    /// True means a verified join. False requests the scoped review sheet.
    /// A legacy join cannot prove an activation and must never be a fallback.
    func perform() async throws -> Bool {
        guard client.supportsActivation, client.canUseComponents(for: original)
        else { throw ComponentActivationError.upgrade }
        guard !client.busy, let item = current else { throw ComponentActivationError.changed }
        if journal.hasPending { return try await reconcile() }
        guard !client.isMember(item) else { throw ComponentActivationError.changed }
        guard Self.canAdd(client: client, item: item) else { throw ComponentActivationError.upgrade }

        // Connector permissions, data initialization and legacy first use
        // belong in the existing review. Its form owns the single preview.
        guard client.supportsFeatureSwitches, item["manifest"]?.items("connectors").isEmpty == true,
              !client.bindings.contains(where: { $0["installation"] == item["id"] }) else { return false }

        let review = try await ComponentActivationReview.preview(client, target: target, intent: Self.intent)
        guard current == item, Self.canAdd(client: client, item: item) else { throw ComponentActivationError.changed }
        let rows = review.plan.items("entries")
        guard rows.allSatisfy({ row in
            ["view", "widget", "skill"].contains(row.text("kind")) && row.text("history") == "first" &&
            row.text("status") == "ready" && row["binding"] == nil && row["connector"] == nil &&
            row.items("resources").isEmpty && row.items("operations").isEmpty &&
            !row.flag("shouldDisable") && !row.flag("restoring")
        }) else { return false }
        try Task.checkCancellation()
        let receipt = try await review.commit(client, journal: journal)
        guard verified(receipt, for: target) else { throw ComponentActivationError.unverified }
        return true
    }
}
