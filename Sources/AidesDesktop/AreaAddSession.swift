import AidesCore
import Foundation
import Observation

/// One presentation owns one Area, a fixed list of installation generations,
/// and the receipts verified here. The package contents always come from the host.
@MainActor @Observable
final class AreaAddSession {
    struct Key: Hashable {
        let id: String
        let generation: String

        init(_ item: ComponentJSON) {
            id = item.fieldID
            generation = item.text("generation")
        }

        @MainActor func resolve(in client: ComponentClient) -> ComponentJSON? {
            let matches = client.installations.filter { $0.fieldID == id }
            guard matches.count == 1, let item = matches.first, item.text("generation") == generation else { return nil }
            return item
        }
    }

    typealias Operation = @MainActor (ComponentJSON) async throws -> Bool

    struct Review: Identifiable {
        let id = UUID()
        let item: ComponentJSON
    }

    let client: ComponentClient
    private let area: UUID
    private let workspaceID: UUID?
    private let current: () -> Bool
    private let pending: (ComponentJSON) -> Bool
    private let recover: Operation
    private let add: Operation
    private var order: [Key]?
    private(set) var added = Set<Key>()
    private(set) var failures = [Key: String]()
    private(set) var review: Review?
    private(set) var refreshing = false
    private var queue = [(key: Key, checkOnly: Bool)]()
    private var closingReview = false
    private var active: Key?
    @ObservationIgnored private var closed = false

    convenience init(workspace: Workspace, area: Area, client: ComponentClient) {
        let host = ComponentUpdateHost.current(workspace)
        let session = ChatSession(workspace)
        let workspaceID = host?.workspace ?? UUID(uuidString: client.catalog?.text("workspaceID") ?? "")
        self.init(client: client, area: area.id, workspaceID: workspaceID, current: {
            host != nil && host == ComponentUpdateHost.current(workspace) &&
                session != nil && session == ChatSession(workspace) &&
                workspace.state.areas.contains { $0.id == area.id && $0.name == area.name }
        }, pending: {
            AreaComponentActivation.hasPending(workspace: workspace, client: client, item: $0)
        }, recover: {
            try await AreaComponentActivation.recover(workspace: workspace, area: area, client: client, item: $0)
        }, add: {
            try await AreaComponentActivation.add(workspace: workspace, area: area, client: client, item: $0)
        })
    }

    init(client: ComponentClient, area: UUID, workspaceID: UUID?, current: @escaping () -> Bool = { true },
         pending: @escaping (ComponentJSON) -> Bool = { _ in false },
         recover: @escaping Operation = { _ in false }, add: @escaping Operation) {
        self.client = client
        self.area = area
        self.workspaceID = workspaceID
        self.current = current
        self.pending = pending
        self.recover = recover
        self.add = add
    }

    var valid: Bool {
        !closed && current() && workspaceID != nil && client.area == area && client.project == nil &&
            (client.catalog == nil || UUID(uuidString: client.catalog?.text("workspaceID") ?? "") == workspaceID)
    }

    /// An incomplete projection is not evidence that the Area has no members.
    var readable: Bool {
        valid && client.areaEnabled && client.membershipProjectionComplete
    }

    var ready: Bool { order != nil }
    var isProcessing: Bool { active != nil || refreshing }

    func reload() async {
        guard valid, !isProcessing, !client.busy else { return }
        refreshing = true
        defer { refreshing = false }
        await client.refresh(force: true)
        reconcile()
    }

    func reconcile() {
        guard readable else { return }
        let members = Set(client.members.map(Key.init))
        if order == nil {
            // A committed join can already appear in membership when a lost
            // reply is checked after relaunch. Only its journal can prove it.
            order = client.installations.compactMap { item in
                let key = Key(item)
                return !members.contains(key) || (item.isRetiredInstallation && pending(item)) ? key : nil
            }
        }
        // Removal on another device invalidates our receipt. Rejoining there
        // must not bring the local Added badge back.
        added.formIntersection(members)
    }

    var candidates: [ComponentJSON] {
        guard readable, let order else { return [] }
        let byKey = Dictionary(uniqueKeysWithValues: client.installations.map { (Key($0), $0) })
        return order.compactMap { key in
            guard let item = byKey[key] else { return nil }
            if item.isRetiredInstallation {
                return pending(item) || busy(key) || added.contains(key) ? item : nil
            }
            return !client.isMember(item) || added.contains(key) || busy(key) || pending(item) ? item : nil
        }
    }

    func busy(_ key: Key) -> Bool { active == key || queue.contains { $0.key == key } }

    func needsReceipt(_ item: ComponentJSON) -> Bool { pending(item) }

    func enqueue(_ item: ComponentJSON) {
        let key = Key(item)
        guard readable, !refreshing, review == nil, !busy(key), !added.contains(key),
              order?.contains(key) == true, let row = key.resolve(in: client) else { return }
        let checkOnly = pending(row)
        guard checkOnly || AreaComponentActivation.canAdd(client: client, item: row) else { return }
        failures[key] = nil
        queue.append((key, checkOnly))
        startNext()
    }

    private func startNext() {
        guard valid, active == nil, !queue.isEmpty else { return }
        let (key, checkOnly) = queue.removeFirst()
        active = key
        // A sheet disappearing must not cancel receipt verification. Leave
        // an in-flight activation alone but do not start another one.
        Task { await perform(key, checkOnly: checkOnly) }
    }

    private func perform(_ key: Key, checkOnly: Bool) async {
        do {
            guard valid, !client.busy else { throw ComponentActivationError.changed }
            await client.refresh(force: true)
            reconcile()
            guard readable, !client.busy, let item = key.resolve(in: client) else {
                throw ComponentActivationError.changed
            }
            if checkOnly || pending(item) {
                guard try await recover(item) else { throw ComponentActivationError.unknown }
            } else {
                guard !client.isMember(item), AreaComponentActivation.canAdd(client: client, item: item)
                else { throw ComponentActivationError.changed }
                let confirmed = try await add(item)
                if !confirmed {
                    guard readable, key.resolve(in: client) == item else { throw ComponentActivationError.changed }
                    review = Review(item: item)
                    return
                }
            }
            try confirm(key)
        } catch {
            failures[key] = AreaComponentActivation.message(error)
        }
        finish()
    }

    private func confirm(_ key: Key) throws {
        guard readable, let item = key.resolve(in: client), client.isMember(item) else {
            throw ComponentActivationError.unverified
        }
        added.insert(key)
        failures[key] = nil
    }

    func endReview(_ request: Review, confirmed: Bool) {
        guard review?.id == request.id, let key = active else { return }
        if confirmed {
            do { try confirm(key) }
            catch { failures[key] = AreaComponentActivation.message(error) }
        }
        closingReview = true
        review = nil
    }

    func reviewDismissed() {
        guard closingReview else { return }
        closingReview = false
        finish()
    }

    private func finish() {
        active = nil
        reconcile()
        startNext()
    }

    func close() {
        closed = true
        queue.removeAll()
    }
}
