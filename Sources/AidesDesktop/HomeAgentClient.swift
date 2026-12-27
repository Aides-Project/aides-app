import AidesCore
import Foundation
import Observation

@MainActor
struct HomeAgentAPI {
    let fetch: @MainActor () async throws -> HomeAgentSnapshot
    let action: @MainActor (HomeAgentAction) async throws -> HomeAgentSnapshot
    let claim: @MainActor (HomeAgentAction) async throws -> HomeAgentClaim

    static func server(_ client: ServerClient) -> Self {
        Self(fetch: { try await client.get(["home"]) },
             action: { try await client.homeAction($0) },
             claim: { try await client.post(["home", "claim"], body: $0) })
    }
}

/// One Home projection per paired desktop, independent of every chat, scene,
/// and open page. The bearer lease still owns every network request.
@MainActor
@Observable
final class HomeAgentClient {
    static let selected = Notification.Name("Aides.HomeAgentSelected")
    private(set) var snapshot: HomeAgentSnapshot?
    private(set) var supported = false
    private(set) var loadFailed = false
    private(set) var isRechecking = false
    private(set) var notificationPermission: String?
    private(set) var pendingSelection: String?
    private let events: NotificationCenter

    init(events: NotificationCenter = .default) { self.events = events }

    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var viewing = Set<UUID>()

    @MainActor
    private final class Session {
        let workspaceID: UUID
        let deviceID: UUID
        let api: HomeAgentAPI
        let notices: HomeAgentNotices
        var minimumRevision: Int
        var validatingTap: String?
        var openedTap: String?
        var reading: Task<Void, Never>?
        var expiry: Task<Void, Never>?
        var delivering: Task<Void, Never>?
        var reconcile = false
        var previousNotices: Set<String>?
        var attempted = Set<String>()
        var checkPermissionAfter = Date.distantPast

        init(workspaceID: UUID, deviceID: UUID, revision: Int, api: HomeAgentAPI, notices: HomeAgentNotices) {
            self.workspaceID = workspaceID
            self.deviceID = deviceID
            self.minimumRevision = revision
            self.api = api
            self.notices = notices
        }

        func identifier(_ item: HomeAgentItem) -> String {
            HomeAgentNotices.identifier(workspaceID: workspaceID, deviceID: deviceID, item: item)
        }
    }

    #if DEBUG
    func preview(_ state: HomeAgentSnapshot) {
        guard session == nil else { return }
        supported = true
        snapshot = state
    }
    #endif

    func connect(workspaceID: UUID, deviceID: UUID, revision: Int, api: HomeAgentAPI, notices: HomeAgentNotices) {
        disconnect()
        session = Session(workspaceID: workspaceID, deviceID: deviceID, revision: revision, api: api, notices: notices)
        supported = true
        observe(revision)
    }

    func disconnect() {
        if let session {
            session.reading?.cancel()
            session.expiry?.cancel()
            session.delivering?.cancel()
            if let prior = session.previousNotices {
                session.notices.withdraw(prior)
            } else {
                // The initial read may fail or be revoked before a cold launch
                // has enumerated banners left by the previous process.
                Task { [weak self, notices = session.notices] in
                    let prior = await notices.delivered()
                    guard self?.session == nil else { return }
                    notices.withdraw(prior.filter { $0.hasPrefix(HomeAgentNotices.prefix) })
                }
            }
        }
        session = nil
        snapshot = nil
        notificationPermission = nil
        pendingSelection = nil
        supported = false
        loadFailed = false
        isRechecking = false
    }

    /// Coalesce changes behind one reader. A preview stream or a repeated
    /// changes-page heartbeat must not continually fetch Home.
    func observe(_ revision: Int) {
        guard let session else { return }
        session.minimumRevision = max(session.minimumRevision, revision)
        if let snapshot, snapshot.revision >= session.minimumRevision {
            if snapshot.settings.notifications && Date.now >= session.checkPermissionAfter {
                scheduleNotices(session)
            }
            return
        }
        if let snapshot, !isRechecking {
            // A permission change may be in this very commit. Invalidate all
            // source and conversation bytes synchronously, before yielding.
            // Keep the same composer, settings and host identity mounted.
            var shell = HomeAgentSnapshot(workspaceID: snapshot.workspaceID, revision: snapshot.revision)
            shell.settings = snapshot.settings
            shell.modelAvailable = snapshot.modelAvailable
            isRechecking = true
            self.snapshot = shell
            session.expiry?.cancel()
            session.expiry = nil
        }
        guard session.reading == nil else { return }
        session.reading = Task { [weak self] in
            defer { session.reading = nil }
            while !Task.isCancelled, self?.session === session {
                let requested = session.minimumRevision
                if let revision = self?.snapshot?.revision, revision >= requested { return }
                await self?.refresh()
                guard requested < session.minimumRevision,
                      (self?.snapshot?.revision ?? -1) < session.minimumRevision else { return }
            }
        }
    }

    @discardableResult
    func refresh() async -> HomeAgentSnapshot? {
        guard let session else { return nil }
        let before = snapshot?.revision
        let requested = session.minimumRevision
        do {
            let projection = try await session.api.fetch()
            guard projection.revision >= requested else { throw ServerError.invalidResponse }
            return try accept(projection, for: session)
        } catch is CancellationError {
            return nil
        } catch {
            // A late failed fetch must not erase a newer successful action.
            guard self.session === session, !Task.isCancelled, before == snapshot?.revision else { return nil }
            snapshot = nil
            isRechecking = false
            loadFailed = true
            session.expiry?.cancel()
            scheduleNotices(session)
            return nil
        }
    }

    @discardableResult
    func perform(_ action: HomeAgentAction) async throws -> HomeAgentSnapshot {
        guard let session, action.workspaceID == session.workspaceID, action.action != .claim,
              !isRechecking || action.action == .delivered || action.action == .failed else {
            throw CancellationError()
        }
        let enabling = action.action == .settings && action.settings?.notifications == true &&
            snapshot?.settings.notifications == false
        let response: HomeAgentSnapshot
        do {
            response = try await session.api.action(action)
        } catch {
            guard self.session === session, !Task.isCancelled else { throw CancellationError() }
            if case ServerError.response(409, _) = error { await refresh() }
            throw error
        }
        let updated = try accept(response, for: session)
        if enabling, updated.settings.notifications {
            // Only this user's explicit change may open a system permission prompt.
            let permission = await session.notices.permission()
            guard self.session === session, snapshot?.settings.notifications == true else { throw CancellationError() }
            if permission == "notDetermined" { await session.notices.authorize() }
            guard self.session === session else { throw CancellationError() }
            scheduleNotices(session)
        }
        return updated
    }

    private func accept(_ value: HomeAgentSnapshot, for session: Session) throws -> HomeAgentSnapshot {
        guard self.session === session, !Task.isCancelled else { throw CancellationError() }
        let all = value.items + value.snoozed
        guard value.workspaceID == session.workspaceID, Set(all.map(\.id)).count == all.count else {
            throw ServerError.invalidResponse
        }
        guard value.revision >= session.minimumRevision, value.revision >= (snapshot?.revision ?? -1) else {
            throw CancellationError()
        }
        var next = value
        let now = Date.now
        next.items.removeAll { $0.expiresAt.map { $0 <= now } == true }
        next.snoozed.removeAll { $0.expiresAt.map { $0 <= now } == true }
        let versions = Dictionary(uniqueKeysWithValues: next.items.map { ($0.id, $0.version) })
        let visible = Set(versions.values)
        next.conversations.removeAll { conversation in
            // An overview can cite many items without being bound to one.
            // Empty row positions represent separate task references.
            for turn in conversation.turns {
                if turn.itemVersions?.contains(where: { !$0.isEmpty && !visible.contains($0) }) == true { return true }
            }
            guard let id = conversation.itemID else { return conversation.itemVersion != nil }
            guard let version = conversation.itemVersion else { return true }
            return versions[id] != version
        }
        let changed = isRechecking || next.items != snapshot?.items || next.snoozed != snapshot?.snoozed ||
            next.settings != snapshot?.settings
        isRechecking = false
        snapshot = next
        loadFailed = false
        if changed {
            scheduleNotices(session)
            session.expiry?.cancel()
            if let expiry = (next.items + next.snoozed).compactMap(\.expiresAt).min() {
                session.expiry = Task { [weak self, weak session] in
                    while expiry > .now {
                        do { try await Task.sleep(for: .seconds(max(0, min(86400, expiry.timeIntervalSinceNow)))) }
                        catch { return }
                    }
                    guard let self, let session, let snapshot = self.snapshot, self.session === session else { return }
                    session.expiry = nil
                    _ = try? self.accept(snapshot, for: session)
                    await self.refresh()
                }
            }
        }
        return next
    }

    func setVisible(_ visible: Bool, window: UUID) {
        if visible { viewing.insert(window) } else { viewing.remove(window) }
    }

    private var activeItems: [HomeAgentItem] { noticeItems.filter { !$0.isRead } }

    private var noticeItems: [HomeAgentItem] {
        guard let snapshot, snapshot.settings.enabled, snapshot.settings.notifications,
              (snapshot.settings.pausedUntil ?? .distantPast) <= .now else { return [] }
        return snapshot.items.filter {
            ($0.eligible || $0.notificationClaimedHere) && ($0.expiresAt ?? .distantFuture) > .now &&
                ($0.eventDate ?? .distantFuture) > .now &&
                !snapshot.settings.muted.contains($0.kind)
        }
    }

    func canPresent(_ identifier: String) -> Bool {
        guard let session, viewing.isEmpty else { return false }
        return activeItems.contains { $0.notificationClaimedHere && session.identifier($0) == identifier }
    }

    /// Keep only the opaque tap until an unobstructed workspace window can
    /// route it. A newly opened sheet can still block the verified response.
    func queueSelection(_ identifier: String) {
        guard let session, identifier.hasPrefix(HomeAgentNotices.prefix) else { return }
        if pendingSelection != identifier { session.openedTap = nil }
        pendingSelection = identifier
    }

    func resumeSelection() async {
        guard let session, let id = pendingSelection, session.validatingTap != id else { return }
        session.validatingTap = id
        defer { if session.validatingTap == id { session.validatingTap = nil } }
        let target: HomeAgentItem?
        if session.openedTap == id {
            // Already marked read by our first .open. Recheck the projection
            // rather than repeat the mutation on a window change.
            let current = await refresh() != nil
            target = current ? noticeItems.first { $0.notificationClaimedHere && session.identifier($0) == id } : nil
        } else {
            target = await resolveNotification(id)
        }
        guard self.session === session, pendingSelection == id else { return }
        guard let target else { pendingSelection = nil; return }
        session.openedTap = id
        events.post(name: Self.selected, object: target)
    }

    func consumeSelection(_ item: HomeAgentItem) -> Bool {
        guard let session, let id = pendingSelection, session.openedTap == id,
              session.identifier(item) == id, snapshot?.items.contains(item) == true else { return false }
        pendingSelection = nil
        session.openedTap = nil
        return true
    }

    /// Tapping a notification never follows a cached destination. Re-fetch
    /// the device projection, then open that exact version on the host.
    func resolveNotification(_ identifier: String) async -> HomeAgentItem? {
        guard let session, identifier.hasPrefix(HomeAgentNotices.prefix),
              await refresh() != nil, self.session === session,
              let item = activeItems.first(where: { $0.notificationClaimedHere && session.identifier($0) == identifier }),
              let updated = try? await perform(.init(workspaceID: session.workspaceID, action: .open, item: item)),
              self.session === session else { return nil }
        return updated.items.first { $0.id == item.id && $0.version == item.version }
    }

    private func scheduleNotices(_ session: Session) {
        session.reconcile = true
        guard session.delivering == nil else { return }
        session.delivering = Task { [weak self] in
            defer { session.delivering = nil }
            while session.reconcile, !Task.isCancelled, self?.session === session {
                session.reconcile = false
                await self?.updateNotices(session)
            }
        }
    }

    private func updateNotices(_ session: Session) async {
        let notices = session.notices
        if session.previousNotices == nil {
            let prior = await notices.delivered()
            guard self.session === session else { return }
            session.previousNotices = prior.filter { $0.hasPrefix(HomeAgentNotices.prefix) }
        }
        let enabled = snapshot?.settings.notifications == true
        let permission = enabled ? await notices.permission() : nil
        guard self.session === session, !isRechecking else { return }
        notificationPermission = permission
        session.checkPermissionAfter = Date.now.addingTimeInterval(60)
        let active = activeItems
        let keep = active.filter { $0.notificationClaimedHere && permission == "authorized" }
        let stale = (session.previousNotices ?? []).subtracting(keep.map { session.identifier($0) })
        notices.withdraw(stale)
        session.previousNotices?.subtract(stale)
        session.attempted.formIntersection(active.map { session.identifier($0) })
        guard permission == "authorized", viewing.isEmpty,
              let item = active.first(where: { $0.eligible && !$0.notificationClaimedHere &&
                  !session.attempted.contains(session.identifier($0)) })
        else { return }
        let identifier = session.identifier(item)
        session.attempted.insert(identifier)
        let request = HomeAgentAction(workspaceID: session.workspaceID, action: .claim, item: item)
        let claim = try? await session.api.claim(request)
        guard self.session === session else { return }
        if claim?.granted != true {
            // A different Mac may already have handled this question. A lost
            // receipt is also ambiguous, so refresh without replaying the claim.
            await refresh()
            return
        }

        // An acknowledgement can race the claim, permission dialog or the
        // add itself. Eligibility ends at claim, validity ends at withdrawal.
        var result = HomeAgentAction.Action.failed
        let verified = await refresh() != nil
        guard self.session === session else { return }
        let access = await notices.permission()
        guard self.session === session else { return }
        notificationPermission = access
        if verified, access == "authorized", canPresent(identifier) {
            do {
                try await notices.post(identifier)
                if self.session === session, canPresent(identifier) {
                    session.previousNotices?.insert(identifier)
                    result = .delivered
                } else {
                    notices.withdraw([identifier])
                }
            } catch { notices.withdraw([identifier]) }
        }
        guard self.session === session,
              snapshot?.items.contains(where: { $0.version == item.version && $0.id == item.id }) == true else { return }
        _ = try? await perform(.init(workspaceID: session.workspaceID, action: result, item: item))
    }
}
