import AidesCore
import Foundation
import Observation

@MainActor
struct HomeAgentAPI {
    let fetch: @MainActor () async throws -> HomeAgentSnapshot
    let action: @MainActor (HomeAgentAction) async throws -> HomeAgentSnapshot
    let claim: @MainActor (HomeAgentAction) async throws -> HomeAgentClaim
    var research: HomeResearchAPI? = nil
    var inputCurrent: @MainActor () -> Bool = { false }

    static func server(_ client: ServerClient, inputCurrent: @escaping @MainActor () -> Bool) -> Self {
        Self(fetch: { try await client.get(["home"]) },
             action: { try await client.homeAction($0) },
             claim: { try await client.post(["home", "claim"], body: $0) },
             research: .server(client), inputCurrent: inputCurrent)
    }
}

extension HomeAgentSnapshot {
    /// The offer belongs only to the current answer in an unbound thread.
    func activeCorrection(_ conversationID: UUID) -> HomeScopeCorrection? {
        guard settings.enabled, let offer = scopeCorrections?[conversationID],
              offer.initial.revision == revision,
              let thread = conversations.first(where: { $0.id == conversationID }),
              !thread.archived, thread.itemID == nil, thread.itemVersion == nil,
              thread.turns.indices.last == offer.initial.turn,
              thread.turns.last?.updatedTaskIDs?.isEmpty != false else { return nil }
        return offer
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
    private var requerying = Set<UUID>()
    private let events: NotificationCenter

    init(events: NotificationCenter = .default) { self.events = events }

    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var viewing = Set<UUID>()
    @ObservationIgnored private var observers: HomeAgentDevice.Observers?
    private var now: Date { session?.notices.device?.now() ?? .now }

    @MainActor
    private final class Session {
        let id = UUID()
        let workspaceID: UUID
        let deviceID: UUID
        let api: HomeAgentAPI
        let notices: HomeAgentNotices
        var minimumRevision: Int
        var generation = 0
        var barriers = Set<HomeAgentDevice.Barrier>()
        var suspended = false
        var validatingTap: String?
        var openedTap: String?
        var reading: Task<Void, Never>?
        var expiry: Task<Void, Never>?
        var delivering: Task<Void, Never>?
        var reconcile = false
        var previousNotices: Set<String>?
        var awaitingConfirmation = Set<String>()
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
        let connection = Session(workspaceID: workspaceID, deviceID: deviceID, revision: revision, api: api, notices: notices)
        session = connection
        observers = notices.device?.observe { [weak self, weak connection] event in
            guard let connection, self?.session === connection else { return }
            self?.deviceChanged(event, connection)
        }
        supported = true
        observe(revision)
    }

    private func withdrawAll(_ session: Session) {
        session.awaitingConfirmation.removeAll()
        if let prior = session.previousNotices {
            session.notices.withdraw(prior)
            session.previousNotices = []
        } else {
            // Cold launch may be revoked or locked before the initial GET.
            Task { [weak self] in
                let prior = await session.notices.delivered()
                guard self?.session == nil || (self?.session === session && session.suspended) else { return }
                session.notices.withdraw(prior.filter { $0.hasPrefix(HomeAgentNotices.prefix) })
            }
        }
    }

    func disconnect() {
        observers = nil
        if let session {
            session.reading?.cancel()
            session.expiry?.cancel()
            session.delivering?.cancel()
            withdrawAll(session)
        }
        session = nil
        requerying.removeAll()
        snapshot = nil
        notificationPermission = nil
        pendingSelection = nil
        supported = false
        loadFailed = false
        isRechecking = false
    }

    /// Invalidate source and conversation bytes synchronously, retaining
    /// the workspace, settings and composer for the user's unsent draft.
    private func mask(_ session: Session) {
        guard !isRechecking else { return }
        isRechecking = true
        session.expiry?.cancel()
        session.expiry = nil
        if let snapshot {
            var shell = HomeAgentSnapshot(workspaceID: snapshot.workspaceID, revision: snapshot.revision)
            shell.settings = snapshot.settings
            shell.modelAvailable = snapshot.modelAvailable
            self.snapshot = shell
        }
    }

    private func deviceChanged(_ event: HomeAgentDevice.Event, _ session: Session) {
        var recheck = false
        switch event {
        case .suspend(let reason): session.barriers.insert(reason)
        case .resume(let reason): session.barriers.remove(reason); recheck = true
        case .recheck: recheck = true
        case .verify: break
        }
        let blocked = !session.barriers.isEmpty || session.notices.device?.interactive() == false
        guard session.suspended != blocked || (recheck && !blocked) else { return }
        session.suspended = blocked
        session.generation += 1
        session.validatingTap = nil
        session.minimumRevision = max(session.minimumRevision, snapshot?.revision ?? 0)
        session.reading?.cancel()
        session.reading = nil
        mask(session)
        if blocked {
            pendingSelection = nil
            session.openedTap = nil
            withdrawAll(session)
        } else {
            observe(session.minimumRevision)
        }
    }

    /// A lock can be observed while a notification or a server request is
    /// in flight, even without an intervening application activation.
    private func available(_ session: Session) -> Bool {
        guard self.session === session, !session.suspended else { return false }
        if session.notices.device?.interactive() == false {
            deviceChanged(.verify, session)
            return false
        }
        return true
    }

    /// A review cannot cross a reconnect or a lock, even on the same device.
    struct ResearchLease: Equatable {
        let workspaceID: UUID
        let deviceID: UUID
        fileprivate let sessionID: UUID
        fileprivate let generation: Int
    }

    var researchLease: ResearchLease? {
        guard !isRechecking, let snapshot, snapshot.settings.enabled, snapshot.research != nil,
              let session, !session.suspended, session.api.research != nil,
              session.workspaceID == snapshot.workspaceID, snapshot.revision >= session.minimumRevision else { return nil }
        return .init(workspaceID: session.workspaceID, deviceID: session.deviceID,
                     sessionID: session.id, generation: session.generation)
    }

    func researchAPI(for lease: ResearchLease) -> HomeResearchAPI? {
        guard researchLease == lease, let session, available(session), !Task.isCancelled else { return nil }
        return session.api.research
    }

    /// Coalesce changes behind one reader. A preview stream or a repeated
    /// changes-page heartbeat must not continually fetch Home.
    func observe(_ revision: Int) {
        guard let session else { return }
        session.minimumRevision = max(session.minimumRevision, revision)
        if session.suspended {
            deviceChanged(.verify, session)
            return
        }
        guard available(session) else { return }
        if let snapshot, !isRechecking, snapshot.revision >= session.minimumRevision {
            if snapshot.settings.notifications && now >= session.checkPermissionAfter {
                scheduleNotices(session)
            }
            return
        }
        if snapshot != nil { mask(session) }
        guard session.reading == nil else { return }
        let generation = session.generation
        session.reading = Task { [weak self] in
            defer { if generation == session.generation { session.reading = nil } }
            while !Task.isCancelled, self?.session === session {
                let requested = session.minimumRevision
                if self?.isRechecking == false, let revision = self?.snapshot?.revision, revision >= requested { return }
                await self?.refresh()
                guard requested < session.minimumRevision,
                      (self?.snapshot?.revision ?? -1) < session.minimumRevision else { return }
            }
        }
    }

    @discardableResult
    func refresh() async -> HomeAgentSnapshot? {
        guard let session, available(session) else { return nil }
        let generation = session.generation
        let before = snapshot?.revision
        let requested = session.minimumRevision
        do {
            let projection = try await session.api.fetch()
            guard generation == session.generation else { return nil }
            guard projection.revision >= requested else { throw ServerError.invalidResponse }
            return try accept(projection, for: session)
        } catch is CancellationError {
            return nil
        } catch {
            // A late failed fetch must not erase a newer successful action.
            guard generation == session.generation, available(session), !Task.isCancelled,
                  before == snapshot?.revision else { return nil }
            snapshot = nil
            isRechecking = false
            loadFailed = true
            session.expiry?.cancel()
            scheduleNotices(session)
            return nil
        }
    }

    func canRequery(_ edit: HomeScopeCorrection.Edit, conversationID: UUID, workspaceID: UUID) -> Bool {
        guard !isRechecking, !requerying.contains(conversationID),
              let snapshot, snapshot.workspaceID == workspaceID,
              let offer = snapshot.activeCorrection(conversationID) else { return false }
        // The shared formatter rejects pending choices and missing or
        // ambiguous device IDs. The generated text is never the POST body.
        return offer.question(for: edit, chinese: false) != nil
    }

    /// An explicit re-query is separate from the composer. Only the host's
    /// pinned edit crosses the wire. A later reply must match the next turn.
    @discardableResult
    func requery(_ edit: HomeScopeCorrection.Edit, conversationID: UUID, workspaceID: UUID,
                 language: String) async throws -> HomeAgentSnapshot {
        guard let offer = snapshot?.activeCorrection(conversationID),
              let expected = offer.question(for: edit, chinese: language == "zh") else { throw CancellationError() }
        var request = HomeAgentAction(workspaceID: workspaceID, action: .ask)
        request.scopeEdit = edit
        request.conversationID = conversationID
        request.language = language
        return try await performScope(request, revision: edit.revision, index: edit.turn + 1,
                                      offered: { $0.activeCorrection(conversationID) == offer },
                                      matches: { $0.scopeQuery == nil && $0.question == expected })
    }

    /// The editor has no role in a list command. Its text stays on this Mac.
    func listTasks(_ query: HomeScopeQuery, conversationID: UUID, workspaceID: UUID,
                   language: String) async throws -> HomeAgentSnapshot {
        guard let snapshot, let index = snapshot.taskListResultIndex(query, in: conversationID)
        else { throw CancellationError() }
        var request = HomeAgentAction(workspaceID: workspaceID, action: .ask)
        request.scopeQuery = query
        request.conversationID = conversationID
        request.language = language
        return try await performScope(request, revision: snapshot.revision, index: index,
                                      offered: { $0.taskListResultIndex(query, in: conversationID) == index },
                                      matches: { $0.scopeQuery == query })
    }

    private func performScope(_ request: HomeAgentAction, revision: Int, index: Int,
                              offered: (HomeAgentSnapshot) -> Bool,
                              matches: (HomeAgentConversation.Turn) -> Bool) async throws -> HomeAgentSnapshot {
        guard let session, available(session), !Task.isCancelled, session.workspaceID == request.workspaceID,
              request.language == "zh" || request.language == "en", !isRechecking,
              let conversationID = request.conversationID, !requerying.contains(conversationID),
              snapshot?.workspaceID == request.workspaceID, snapshot.map(offered) == true else {
            throw CancellationError()
        }
        requerying.insert(conversationID)
        defer { if self.session === session { requerying.remove(conversationID) } }
        let generation = session.generation

        func receipt() -> HomeAgentSnapshot? {
            guard available(session), !Task.isCancelled, !isRechecking, let current = snapshot,
                  current.revision > revision, current.revision >= session.minimumRevision,
                  request.scopeQuery == nil || current.scopeQueryVersion == 1,
                  current.settings.enabled, let thread = current.conversations.first(where: { $0.id == conversationID }),
                  !thread.archived, thread.itemID == nil, thread.itemVersion == nil,
                  thread.turns.indices.contains(index), matches(thread.turns[index]) else { return nil }
            return current
        }

        let response: HomeAgentSnapshot
        do {
            response = try await session.api.action(request)
        } catch {
            guard available(session), !Task.isCancelled else { throw CancellationError() }
            // A lost reply can follow a committed request. Join an active
            // subscription read or recheck once, never submit a second POST.
            if isRechecking {
                await session.reading?.value
            } else if snapshot?.revision == revision {
                switch error {
                case is URLError, ServerError.response(409, _), ServerError.response(504, _): await refresh()
                default: break
                }
            }
            if let current = receipt() { return current }
            guard available(session), generation == session.generation, !isRechecking,
                  snapshot.map(offered) == true else { throw CancellationError() }
            throw error
        }
        guard available(session), !Task.isCancelled, response.workspaceID == request.workspaceID,
              response.revision > revision else { throw CancellationError() }
        if generation == session.generation, response.revision >= session.minimumRevision,
           response.revision > (snapshot?.revision ?? -1) {
            _ = try accept(response, for: session)
        } else if isRechecking || (snapshot?.revision ?? -1) < response.revision {
            observe(response.revision)
            await session.reading?.value
        }
        guard let current = receipt(), current.revision >= response.revision else { throw CancellationError() }
        return current
    }

    @discardableResult
    func perform(_ action: HomeAgentAction) async throws -> HomeAgentSnapshot {
        guard let session, available(session), action.workspaceID == session.workspaceID, action.action != .claim,
              action.scopeEdit == nil, action.scopeQuery == nil,
              !isRechecking || action.action == .delivered || action.action == .failed else {
            throw CancellationError()
        }
        // Only a free-form submission needs the live input policy. Structured
        // queries have their own receipt path and never carry editor text.
        if action.action == .ask {
            guard action.inputPolicyVersion == AppState.currentInputPolicy, session.api.inputCurrent()
            else { throw CancellationError() }
        } else if action.question != nil { throw CancellationError() }
        let generation = session.generation
        if let id = action.itemID, action.action != .delivered, action.action != .failed {
            guard let snapshot, (snapshot.items + snapshot.snoozed).contains(where: {
                $0.id == id && $0.version == action.version && ($0.expiresAt ?? .distantFuture) > now
            }) else { throw CancellationError() }
        }
        let enabling = action.action == .settings && action.settings?.notifications == true &&
            snapshot?.settings.notifications == false
        let previousTurns = action.conversationID.flatMap { id in
            snapshot?.conversations.first { $0.id == id }?.turns.count
        } ?? 0
        let response: HomeAgentSnapshot
        do {
            response = try await session.api.action(action)
        } catch {
            guard self.session === session, !Task.isCancelled else { throw CancellationError() }
            if case ServerError.response(409, _) = error { await refresh() }
            throw error
        }
        let superseded = response.revision < max(session.minimumRevision, snapshot?.revision ?? -1)
        if generation != session.generation || (action.action == .ask && superseded) {
            guard action.action == .ask, response.workspaceID == session.workspaceID else { throw CancellationError() }
            return try await confirmQuestion(action, after: previousTurns, revision: response.revision, for: session)
        }
        let updated = try accept(response, for: session)
        if enabling, updated.settings.notifications {
            // Only this user's explicit change may open a system permission prompt.
            let permission = await session.notices.permission()
            guard available(session), snapshot?.settings.notifications == true else { throw CancellationError() }
            if permission == "notDetermined" { await session.notices.authorize() }
            guard self.session === session else { throw CancellationError() }
            scheduleNotices(session)
        }
        return updated
    }

    /// The host commits before replying. A newer subscription update can
    /// overtake the POST, so reuse its verified projection or join its reader.
    /// Never install the late body or repeat the question.
    private func confirmQuestion(_ action: HomeAgentAction, after previousTurns: Int, revision: Int,
                                 for session: Session) async throws -> HomeAgentSnapshot {
        guard available(session), !Task.isCancelled, let id = action.conversationID,
              let question = action.question?.trimmed else { throw CancellationError() }
        if isRechecking || (snapshot?.revision ?? -1) < max(revision, session.minimumRevision) {
            observe(revision)
            await session.reading?.value
        }
        guard available(session), !Task.isCancelled, !isRechecking, let current = snapshot,
              current.revision >= max(revision, session.minimumRevision), current.settings.enabled,
              let thread = current.conversations.first(where: { $0.id == id }),
              !thread.archived, thread.itemID == action.itemID, thread.itemVersion == action.version,
              thread.turns.dropFirst(previousTurns).contains(where: {
                  $0.scopeQuery == nil && $0.question == question
              }) else {
            throw CancellationError()
        }
        return current
    }

    private func accept(_ value: HomeAgentSnapshot, for session: Session) throws -> HomeAgentSnapshot {
        guard available(session), !Task.isCancelled else { throw CancellationError() }
        let all = value.items + value.snoozed
        guard value.workspaceID == session.workspaceID, Set(all.map(\.id)).count == all.count else {
            throw ServerError.invalidResponse
        }
        guard value.revision >= session.minimumRevision, value.revision >= (snapshot?.revision ?? -1) else {
            throw CancellationError()
        }
        var next = value
        if let tasks = next.research {
            let device = session.deviceID
            var requests = Set<UUID>(), ids = Set<UUID>()
            if !tasks.allSatisfy({ task in
                task.belongs(workspace: session.workspaceID, device: device) &&
                    requests.insert(task.reference.requestID).inserted && ids.insert(task.id).inserted
            }) {
                next.research = []
            }
        }
        let now = self.now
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
        if let offers = next.scopeCorrections {
            next.scopeCorrections = offers.filter { next.activeCorrection($0.key) != nil }
        }
        if let turns = next.nextScopeTurns {
            next.nextScopeTurns = turns.filter { next.nextTaskPage($0.key) != nil }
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
                    while let time = self?.now, expiry > time {
                        do { try await Task.sleep(for: .seconds(min(86400, expiry.timeIntervalSince(time)))) }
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
        let now = self.now
        guard let snapshot, !isRechecking, snapshot.settings.enabled, snapshot.settings.notifications,
              (snapshot.settings.pausedUntil ?? .distantPast) <= now else { return [] }
        return snapshot.items.filter {
            ($0.eligible || $0.notificationClaimedHere) && ($0.expiresAt ?? .distantFuture) > now &&
                ($0.eventDate ?? .distantFuture) > now &&
                !snapshot.settings.muted.contains($0.kind)
        }
    }

    func canPresent(_ identifier: String) -> Bool {
        guard let session, available(session), viewing.isEmpty, notificationPermission == "authorized" else { return false }
        return activeItems.contains { $0.notificationClaimedHere && session.identifier($0) == identifier }
    }

    /// Keep only the opaque tap until an unobstructed workspace window can
    /// route it. A newly opened sheet can still block the verified response.
    func queueSelection(_ identifier: String) {
        guard let session, available(session), identifier.hasPrefix(HomeAgentNotices.prefix) else { return }
        if pendingSelection != identifier { session.openedTap = nil }
        pendingSelection = identifier
    }

    func resumeSelection() async {
        guard let session, available(session), !isRechecking, let id = pendingSelection,
              session.validatingTap != id else { return }
        let generation = session.generation
        session.validatingTap = id
        defer { if generation == session.generation, session.validatingTap == id { session.validatingTap = nil } }
        let target: HomeAgentItem?
        if session.openedTap == id {
            // Already marked read by our first .open. Recheck the projection
            // rather than repeat the mutation on a window change.
            let current = await mayFollowTap(session) ? await refresh() != nil : false
            target = current ? noticeItems.first { $0.notificationClaimedHere && session.identifier($0) == id } : nil
        } else {
            target = await resolveNotification(id)
        }
        guard available(session), generation == session.generation, pendingSelection == id else { return }
        guard let target else { pendingSelection = nil; return }
        session.openedTap = id
        events.post(name: Self.selected, object: target)
    }

    func consumeSelection(_ item: HomeAgentItem) -> Bool {
        guard let session, available(session), let id = pendingSelection, session.openedTap == id,
              (item.expiresAt ?? .distantFuture) > now,
              session.identifier(item) == id, snapshot?.items.contains(item) == true else { return false }
        pendingSelection = nil
        session.openedTap = nil
        return true
    }

    private func mayFollowTap(_ session: Session) async -> Bool {
        guard available(session) else { return false }
        guard session.notices.device != nil else { return true }
        let generation = session.generation
        let access = await session.notices.permission()
        guard generation == session.generation, available(session) else { return false }
        notificationPermission = access
        if access != "authorized" { scheduleNotices(session) }
        return access == "authorized"
    }

    /// Tapping a notification never follows a cached destination. Re-fetch
    /// the device projection, then open that exact version on the host.
    func resolveNotification(_ identifier: String) async -> HomeAgentItem? {
        guard let session, identifier.hasPrefix(HomeAgentNotices.prefix),
              await mayFollowTap(session), await refresh() != nil, self.session === session,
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
        guard available(session), !isRechecking else { return }
        let notices = session.notices
        let generation = session.generation
        func current() -> Bool {
            available(session) && session.generation == generation && !isRechecking
        }
        // add() only means the OS accepted the request. Report a receipt
        // solely for an observed delivery of our current, claimed version.
        var delivered = Set<String>()
        if session.previousNotices == nil || !session.awaitingConfirmation.isEmpty {
            delivered = await notices.delivered()
            guard current() else { return }
            if session.previousNotices == nil {
                session.previousNotices = delivered.filter { $0.hasPrefix(HomeAgentNotices.prefix) }
            }
        }
        let enabled = snapshot?.settings.notifications == true
        let permission = enabled ? await notices.permission() : nil
        guard current() else { return }
        notificationPermission = permission
        if notices.device != nil, permission != "authorized" {
            pendingSelection = nil
            session.openedTap = nil
        }
        session.checkPermissionAfter = now.addingTimeInterval(60)
        let active = activeItems
        let keep = active.filter { $0.notificationClaimedHere && permission == "authorized" }
        let identifiers = Set(keep.map { session.identifier($0) })
        let stale = (session.previousNotices ?? []).subtracting(identifiers)
        notices.withdraw(stale)
        session.previousNotices?.subtract(stale)
        session.awaitingConfirmation.formIntersection(identifiers)
        session.attempted.formIntersection(active.map { session.identifier($0) })
        let confirmed = session.awaitingConfirmation.intersection(delivered)
        if let item = keep.first(where: { confirmed.contains(session.identifier($0)) }) {
            session.awaitingConfirmation.remove(session.identifier(item))
            _ = try? await perform(.init(workspaceID: session.workspaceID, action: .delivered, item: item))
            session.reconcile = true
            return
        }
        guard permission == "authorized", viewing.isEmpty,
              let item = active.first(where: { $0.eligible && !$0.notificationClaimedHere &&
                  !session.attempted.contains(session.identifier($0)) })
        else { return }
        let identifier = session.identifier(item)
        session.attempted.insert(identifier)
        let request = HomeAgentAction(workspaceID: session.workspaceID, action: .claim, item: item)
        let claim = try? await session.api.claim(request)
        // Our own claim increments the workspace revision. The subscriber
        // may already have masked the projection; the fresh GET below
        // verifies that revision before allowing any system submission.
        guard available(session), session.generation == generation else { return }
        if claim?.granted != true {
            // A different Mac may already have handled this question. A lost
            // receipt is also ambiguous, so refresh without replaying the claim.
            await refresh()
            return
        }

        // An acknowledgement can race the claim, permission dialog or the
        // add itself. Eligibility ends at claim, validity ends at withdrawal.
        guard await refresh() != nil, current() else { return }
        let access = await notices.permission()
        guard current() else { return }
        notificationPermission = access
        if access == "authorized", canPresent(identifier) {
            session.previousNotices?.insert(identifier)
            do {
                try await notices.post(identifier)
                guard current(), canPresent(identifier) else {
                    notices.withdraw([identifier])
                    return
                }
                session.awaitingConfirmation.insert(identifier)
                session.reconcile = true
                return
            } catch {
                notices.withdraw([identifier])
                session.previousNotices?.remove(identifier)
            }
        }
        guard current(), activeItems.contains(where: {
            $0.notificationClaimedHere && session.identifier($0) == identifier
        }) else { return }
        _ = try? await perform(.init(workspaceID: session.workspaceID, action: .failed, item: item))
    }
}
