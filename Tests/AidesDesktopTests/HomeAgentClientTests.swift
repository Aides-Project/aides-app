import AidesCore
import AppKit
import Foundation
import Testing
import UserNotifications
@testable import AidesDesktop

/// No real URL, macOS notification center, settings, or device pairing.
@MainActor
private final class HomePeer {
    var state = HomeAgentSnapshot(workspaceID: UUID(), revision: 1)
    let device = UUID()
    let applicationEvents = NotificationCenter()
    let workspaceEvents = NotificationCenter()
    var now = Date(timeIntervalSince1970: 2_000_000_000)
    var interactive = true
    var submitOnly = false
    var checks = 0
    var permission = "authorized"
    var prompts = 0
    var reads = 0
    var claims = 0
    var grant = true
    var failPost = false
    var onClaim: (() -> Void)?
    var onPost: (() -> Void)?
    var delayed: CheckedContinuation<HomeAgentSnapshot, Never>?
    var delayedAnswer: CheckedContinuation<HomeAgentSnapshot, Never>?
    var hold = false
    var actions = [HomeAgentAction.Action]()
    var requests = [HomeAgentAction]()
    var delivered = Set<String>()
    var posts = [String]()

    init() {
        var item = HomeAgentItem(id: "private-source", version: "private-version", kind: .meeting)
        item.eligible = true
        item.expiresAt = now.addingTimeInterval(600)
        state.items = [item]
        state.settings.notifications = true
    }

    func attach(_ home: HomeAgentClient) {
        let api = HomeAgentAPI(fetch: {
            self.reads += 1
            if self.hold { return await withCheckedContinuation { self.delayed = $0 } }
            return self.state
        }, action: { request in
            self.actions.append(request.action)
            self.requests.append(request)
            if request.action == .ask {
                return await withCheckedContinuation { self.delayedAnswer = $0 }
            }
            if let settings = request.settings { self.state.settings = settings }
            if request.action == .open { self.state.items[0].isRead = true }
            self.advance()
            return self.state
        }, claim: { request in
            self.claims += 1
            #expect(request.action == .claim)
            #expect(request.workspaceID == self.state.workspaceID)
            #expect(request.itemID == self.state.items.first?.id)
            #expect(request.version == self.state.items.first?.version)
            self.state.items[0].eligible = false
            self.state.items[0].notificationClaimedHere = self.grant
            self.onClaim?()
            return HomeAgentClaim(granted: self.grant)
        })
        let notices = HomeAgentNotices(permission: { self.permission }, authorize: {
            self.prompts += 1
            self.permission = "authorized"
        }, delivered: {
            self.checks += 1
            return self.delivered
        }, withdraw: { self.delivered.subtract($0) }, post: { identifier in
            self.posts.append(identifier)
            if self.failPost { throw ServerError.invalidResponse }
            self.onPost?()
            if !self.submitOnly { self.delivered.insert(identifier) }
        }, device: HomeAgentDevice(application: applicationEvents, workspace: workspaceEvents,
                                  interactive: { self.interactive }, now: { self.now }))
        home.connect(workspaceID: state.workspaceID, deviceID: device, revision: state.revision,
                     api: api, notices: notices)
    }

    func advance() {
        var next = HomeAgentSnapshot(workspaceID: state.workspaceID, revision: state.revision + 1)
        next.items = state.items
        next.settings = state.settings
        next.conversations = state.conversations
        next.scopeQueryVersion = state.scopeQueryVersion
        state = next
    }
}

@MainActor
struct HomeAgentClientTests {
    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "Timed out waiting for a Home projection or notification")
    }

    @Test func deliveredOnceAndWithdrawnOnRemoteCompletionWithoutOpeningHome() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.delivered = ["record.unrelated", "home-agent.obsolete"]
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let identifier = try #require(peer.posts.first)
        #expect(identifier.hasPrefix("home-agent.") && !identifier.contains("private"))
        #expect(!identifier.contains(peer.state.workspaceID.uuidString))
        #expect(peer.delivered == ["record.unrelated", identifier])
        for _ in 0..<100 { home.observe(peer.state.revision) }
        #expect(peer.reads == 2 && peer.claims == 1)
        peer.state.items = []
        peer.advance()
        home.observe(peer.state.revision)
        try await waitFor { home.snapshot?.items.isEmpty == true && peer.delivered == ["record.unrelated"] }
        #expect(await home.resolveNotification(identifier) == nil)
        #expect(peer.actions == [.delivered])
    }

    @Test func staleTapMustFetchTheSourceAgainAndMatchTheExactVersion() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let identifier = try #require(peer.posts.first)
        let old = peer.state.items[0]
        peer.state.items = [HomeAgentItem(id: old.id, version: "revised", kind: old.kind)]
        peer.advance()
        #expect(await home.resolveNotification(identifier) == nil)
        #expect(peer.actions == [.delivered] && peer.reads == 3)
    }

    @Test func currentTapOpensOnlyTheClaimedItemAndAcknowledgesIt() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let identifier = try #require(peer.posts.first)
        let opened = try #require(await home.resolveNotification(identifier))
        #expect(opened.id == peer.state.items.first?.id && opened.isRead)
        #expect(peer.actions == [.delivered, .open])
        #expect(await home.resolveNotification(identifier) == nil)
    }

    @Test(arguments: ["denied", "notDetermined", "unavailable"])
    func deniedDevicesNeverClaimOrPromptInTheBackground(_ permission: String) async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.permission = permission
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.notificationPermission == permission }
        #expect(home.snapshot?.items.count == 1)
        #expect(peer.prompts == 0 && peer.claims == 0 && peer.posts.isEmpty)
    }

    @Test func explicitEnablementCanPromptButViewingTheSameRecordSuppressesItsNotice() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        let first = UUID(), second = UUID()
        peer.state.settings.notifications = false
        peer.permission = "notDetermined"
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.snapshot != nil }
        let visible = HomeAgentReading.Reference(try #require(peer.state.items.first))
        home.setVisible(visible, window: first)
        home.setVisible(visible, window: second)
        home.setVisible(nil, window: first)
        var action = HomeAgentAction(workspaceID: peer.state.workspaceID, action: .settings)
        action.settings = peer.state.settings
        action.settings?.notifications = true
        try await home.perform(action)
        try await waitFor { home.notificationPermission == "authorized" }
        #expect(peer.prompts == 1 && peer.claims == 0 && peer.posts.isEmpty)
    }

    @Test(arguments: ["otherRecord", "olderVersion"])
    func viewingADifferentRecordDoesNotSuppressDelivery(_ change: String) async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.state.settings.notifications = false
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.snapshot != nil }
        let current = try #require(peer.state.items.first)
        let other = HomeAgentItem(id: change == "otherRecord" ? "other" : current.id,
                                  version: change == "olderVersion" ? "old" : current.version, kind: current.kind)
        let window = UUID()
        home.setVisible(.init(other), window: window)
        var action = HomeAgentAction(workspaceID: peer.state.workspaceID, action: .settings)
        action.settings = peer.state.settings
        action.settings?.notifications = true
        try await home.perform(action)
        try await waitFor { peer.actions == [.settings, .delivered] }
        let banner = try #require(peer.posts.first)
        #expect(peer.claims == 1 && peer.posts.count == 1 && home.canPresent(banner))
        home.setVisible(.init(current), window: window)
        #expect(!home.canPresent(banner))
        home.setVisible(nil, window: window)
        #expect(home.canPresent(banner))
    }

    @Test func changingWorkspacesRetiresALateResponseAndRejectsOldActions() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), old = HomePeer(), new = HomePeer()
        old.hold = true
        old.attach(home)
        try await waitFor { old.delayed != nil }
        home.disconnect()
        #expect(home.snapshot == nil && !home.supported)
        new.state.items = []
        new.attach(home)
        defer { home.disconnect() }
        old.delayed?.resume(returning: old.state)
        old.delayed = nil
        try await waitFor { home.snapshot == new.state }
        let action = HomeAgentAction(workspaceID: old.state.workspaceID, action: .open, item: old.state.items[0])
        await #expect(throws: CancellationError.self) { try await home.perform(action) }
        #expect(old.claims == 0 && new.claims == 0 && new.actions.isEmpty)
    }

    @Test func anOldGetCannotUndoANewerMutation() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.state.settings.notifications = false
        let stale = peer.state
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.snapshot == stale }
        peer.hold = true
        let pending = Task { await home.refresh() }
        try await waitFor { peer.delayed != nil }
        try await home.perform(.init(workspaceID: stale.workspaceID, action: .open, item: stale.items[0]))
        peer.delayed?.resume(returning: stale)
        peer.delayed = nil
        _ = await pending.value
        #expect(home.snapshot?.items.first?.isRead == true)
    }

    @Test func deliveryFailureDoesNotRemoveTheUnderlyingItemOrRetryThePost() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.failPost = true
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.failed] }
        #expect(home.snapshot?.items.count == 1)
        await home.refresh()
        #expect(peer.posts.count == 1 && peer.claims == 1 && peer.delivered.isEmpty)
    }

    @Test func losingPermissionWhileClaimingReportsFailureWithoutPosting() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.onClaim = { [weak peer] in peer?.permission = "denied" }
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.failed] }
        #expect(peer.claims == 1 && peer.posts.isEmpty)
    }

    @Test func revisionImmediatelyMasksEvidenceAndRejectsActionsUntilTheNewestRead() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.state.settings.notifications = false
        peer.state.items[0].sourceNames = ["Protected title"]
        var conversation = HomeAgentConversation()
        conversation.turns = [.init(question: "Why?", answer: "Sensitive answer")]
        peer.state.conversations = [conversation]
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.snapshot?.conversations.count == 1 }
        let original = peer.state.items[0]
        peer.hold = true
        peer.advance()
        let delayed = peer.state
        home.observe(delayed.revision)
        // No main-actor yield before these checks.
        #expect(home.isRechecking)
        #expect(home.snapshot?.items.isEmpty == true && home.snapshot?.snoozed.isEmpty == true)
        #expect(home.snapshot?.conversations.isEmpty == true)
        let old = HomeAgentAction(workspaceID: peer.state.workspaceID, action: .open, item: original)
        await #expect(throws: CancellationError.self) { try await home.perform(old) }
        try await waitFor { peer.delayed != nil }
        peer.advance()
        peer.state.items = []
        peer.state.conversations = []
        for _ in 0..<100 { home.observe(peer.state.revision) }
        peer.delayed?.resume(returning: delayed)
        peer.delayed = nil
        try await waitFor { peer.delayed != nil }
        #expect(home.isRechecking && home.snapshot?.items.isEmpty == true)
        peer.hold = false
        peer.delayed?.resume(returning: peer.state)
        peer.delayed = nil
        try await waitFor { home.snapshot == peer.state && !home.isRechecking }
        #expect(peer.reads == 3 && peer.actions.isEmpty && !home.loadFailed)
    }

    @Test func coldTapAttachesOnceAndAHotReplayCannotOpenTheSameReadItem() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.state.items[0].eligible = false
        peer.state.items[0].notificationClaimedHere = true
        let identifier = HomeAgentNotices.identifier(workspaceID: peer.state.workspaceID,
            deviceID: peer.device, item: peer.state.items[0])
        var taps = HomeAgentTapQueue()
        let waiting = taps.receive(identifier, home: nil, restoring: true)
        #expect(!waiting)
        peer.attach(home)
        defer { home.disconnect() }
        let attached = taps.attach(home)
        let repeated = taps.attach(home)
        #expect(attached && !repeated)
        await home.resumeSelection()
        let opened = try #require(home.snapshot?.items.first)
        #expect(home.consumeSelection(opened))
        let received = taps.receive(identifier, home: home, restoring: false)
        #expect(received)
        await home.resumeSelection()
        #expect(!home.consumeSelection(opened) && home.pendingSelection == nil)
        #expect(peer.actions == [.open])
    }

    @Test func signedOutTapCannotBeCarriedIntoANewWorkspace() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        var taps = HomeAgentTapQueue()
        let identifier = HomeAgentNotices.identifier(workspaceID: UUID(), deviceID: peer.device, item: peer.state.items[0])
        let ignored = taps.receive(identifier, home: nil, restoring: false)
        #expect(!ignored)
        peer.state.settings.notifications = false
        peer.attach(home)
        defer { home.disconnect() }
        let attached = taps.attach(home)
        #expect(!attached)
        let received = taps.receive(identifier, home: home, restoring: false)
        #expect(received)
        await home.resumeSelection()
        #expect(home.pendingSelection == nil && peer.actions.isEmpty)
    }

    @Test func tapWaitsForAnUnobstructedWindowAndOnlyOneWindowConsumesIt() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let identifier = try #require(peer.posts.first)
        home.queueSelection(identifier)
        #expect(home.pendingSelection == identifier && peer.actions == [.delivered])
        await home.resumeSelection()
        let item = try #require(home.snapshot?.items.first)
        #expect(item.isRead && home.pendingSelection != nil)
        // A sheet temporarily blocked the first window while its network
        // request was in flight. A second window must resolve the tap again.
        let reads = peer.reads
        await home.resumeSelection()
        #expect(peer.reads == reads + 1)
        #expect(home.consumeSelection(item))
        #expect(!home.consumeSelection(item) && home.pendingSelection == nil)
        #expect(peer.actions == [.delivered, .open])
    }

    @Test func pendingTapDoesNotFollowAChangedSourceOrRetiredLease() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.attach(home)
        try await waitFor { peer.actions == [.delivered] }
        let identifier = try #require(peer.posts.first)
        home.queueSelection(identifier)
        let item = try #require(home.snapshot?.items.first)
        peer.state.items = []
        peer.advance()
        await home.resumeSelection()
        #expect(!home.consumeSelection(item) && home.pendingSelection == nil)
        home.queueSelection(identifier)
        home.disconnect()
        #expect(home.pendingSelection == nil)
    }

    @Test func losingTheClaimToAnotherDeviceShowsItsLatestStateWithoutRetrying() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.grant = false
        peer.onClaim = { [weak peer] in
            peer?.state.items[0].isRead = true
            peer?.advance()
        }
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.snapshot?.items.first?.isRead == true }
        for _ in 0..<10 { home.observe(peer.state.revision) }
        #expect(peer.claims == 1 && peer.posts.isEmpty && peer.actions.isEmpty)
    }

    @Test func aClaimedNoticeIsRemovedWhenAnotherDeviceReadsTheItem() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let identifier = try #require(peer.posts.first)
        peer.state.items[0].isRead = true
        peer.advance()
        home.observe(peer.state.revision)
        try await waitFor { peer.delivered.isEmpty && home.snapshot?.items.first?.isRead == true }
        #expect(await home.resolveNotification(identifier) == nil)
        #expect(peer.actions == [.delivered] && peer.claims == 1)
    }

    @Test func immediatelyResolvedClaimIsRecheckedBeforePosting() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.onClaim = { [weak peer] in
            peer?.state.items = []
            peer?.advance()
        }
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.snapshot?.items.isEmpty == true }
        #expect(peer.reads == 2 && peer.claims == 1 && peer.posts.isEmpty)
    }

    @Test func clearingTheDeliveryLedgerInvalidatesAnOtherwiseIdenticalTap() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let identifier = try #require(peer.posts.first)
        peer.state.items[0].notificationClaimedHere = false
        peer.advance()
        #expect(await home.resolveNotification(identifier) == nil)
        try await waitFor { peer.delivered.isEmpty }
        #expect(peer.actions == [.delivered])
    }

    @Test func expiredEvidenceAndBoundConversationDisappearTogether() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.state.items[0].expiresAt = .distantPast
        var privateTurn = HomeAgentConversation()
        privateTurn.itemID = peer.state.items[0].id
        privateTurn.itemVersion = peer.state.items[0].version
        privateTurn.turns = [.init(question: "Why?", answer: "Private response")]
        peer.state.conversations = [privateTurn]
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.snapshot != nil }
        #expect(home.snapshot?.items.isEmpty == true && home.snapshot?.conversations.isEmpty == true)
        #expect(peer.claims == 0)
    }

    @Test func overviewTurnsCannotOutliveAnyOfTheirReferencedItems() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.state.settings.notifications = false
        let item = peer.state.items[0]
        var reply = HomeAgentConversation.Turn(question: "What needs me?", answer: "A protected overview")
        // Empty positions refer to standalone tasks, not missing items.
        reply.itemVersions = ["", item.version]
        var overview = HomeAgentConversation()
        overview.turns = [reply]
        let ordinary = HomeAgentConversation()
        peer.state.conversations = [overview, ordinary]
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.snapshot?.conversations == [overview, ordinary] }
        peer.state.items[0].expiresAt = .distantPast
        peer.advance()
        await home.refresh()
        #expect(home.snapshot?.conversations == [ordinary])
    }

    @Test func malformedWorkspaceIsRejectedAndLoadCanRecover() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        let valid = peer.state
        peer.hold = true
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.delayed != nil }
        #expect(!home.loadFailed && home.snapshot == nil)
        peer.delayed?.resume(returning: HomeAgentSnapshot(workspaceID: UUID(), revision: 2))
        peer.delayed = nil
        try await waitFor { home.loadFailed }
        #expect(home.snapshot == nil)
        peer.hold = false
        peer.state = valid
        peer.state.settings.notifications = false
        await home.refresh()
        #expect(!home.loadFailed && home.snapshot == peer.state)
    }

    @Test func disconnectDuringPostWithdrawsTheLateBanner() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.onPost = { [weak home] in home?.disconnect() }
        peer.attach(home)
        try await waitFor { peer.posts.count == 1 && peer.delivered.isEmpty }
        #expect(home.snapshot == nil && peer.actions.isEmpty)
    }
}

extension HomeAgentClientTests {
    @Test func sleepAndSessionChangesRevokeVisibleEvidenceUntilEveryBarrierHasCleared() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.delivered = ["record.keep"]
        var thread = HomeAgentConversation()
        thread.turns = [.init(question: "My question", answer: "Private reply")]
        peer.state.conversations = [thread]
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let id = try #require(peer.posts.first)
        home.queueSelection(id)
        let reads = peer.reads
        peer.workspaceEvents.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(home.supported && home.isRechecking && home.pendingSelection == nil)
        #expect(home.snapshot?.items.isEmpty == true && home.snapshot?.conversations.isEmpty == true)
        #expect(!home.canPresent(id) && peer.delivered == ["record.keep"])
        peer.workspaceEvents.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        peer.workspaceEvents.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        peer.workspaceEvents.post(name: NSWorkspace.didWakeNotification, object: nil)
        peer.applicationEvents.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        peer.workspaceEvents.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        #expect(await home.refresh() == nil)
        #expect(await home.resolveNotification(id) == nil)
        #expect(peer.reads == reads && peer.actions == [.delivered])
        peer.now.addTimeInterval(900)
        peer.state.conversations = []
        peer.workspaceEvents.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try await waitFor { !home.isRechecking && peer.reads > reads }
        #expect(home.snapshot?.items.isEmpty == true && home.snapshot?.conversations.isEmpty == true)
        #expect(peer.posts == [id] && peer.claims == 1)
    }

    @Test func lockedAtLaunchOrDuringSystemSubmissionCannotDeliverOrFollowTheOldBanner() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.interactive = false
        peer.delivered = ["record.keep", "home-agent.old"]
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.delivered == ["record.keep"] }
        #expect(peer.claims == 0 && peer.reads == 0 && home.isRechecking)
        peer.onPost = { [weak peer] in peer?.interactive = false }
        peer.interactive = true
        peer.applicationEvents.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await waitFor { peer.posts.count == 1 && home.isRechecking }
        let id = try #require(peer.posts.first)
        #expect(!home.canPresent(id) && peer.delivered == ["record.keep"])
        await #expect(throws: CancellationError.self) {
            try await home.perform(.init(workspaceID: peer.state.workspaceID, action: .open, item: peer.state.items[0]))
        }
        peer.state.items = []
        peer.advance()
        home.observe(peer.state.revision)
        peer.applicationEvents.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(home.isRechecking && peer.actions.isEmpty)
        peer.interactive = true
        peer.applicationEvents.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await waitFor { home.snapshot == peer.state && !home.isRechecking }
        #expect(await home.resolveNotification(id) == nil)
        #expect(peer.actions.isEmpty && peer.claims == 1)
    }

    @Test func foregroundInvalidatesAnOlderReadEvenWithoutARevisionChange() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.state.settings.notifications = false
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { home.snapshot == peer.state }
        let stale = peer.state
        peer.hold = true
        let delayed = Task { await home.refresh() }
        try await waitFor { peer.delayed != nil }
        peer.hold = false
        peer.state.items = []
        peer.applicationEvents.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(home.isRechecking && home.snapshot?.items.isEmpty == true)
        try await waitFor { home.snapshot == peer.state && !home.isRechecking }
        peer.delayed?.resume(returning: stale)
        peer.delayed = nil
        let oldResult = await delayed.value
        #expect(oldResult == nil && home.snapshot == peer.state)
        #expect(peer.reads == 3 && peer.claims == 0)
    }

    @Test func changingTimeZoneKeepsAbsoluteDeadlinesAndClockJumpExpiresEvidence() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        let deadline = try #require(peer.state.items.first?.expiresAt)
        var overview = HomeAgentConversation()
        var turn = HomeAgentConversation.Turn(question: "What changed?", answer: "Private summary")
        turn.itemVersions = [peer.state.items[0].version]
        overview.turns = [turn]
        peer.state.conversations = [overview]
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let id = try #require(peer.posts.first)
        let reads = peer.reads
        peer.applicationEvents.post(name: .NSSystemTimeZoneDidChange, object: nil)
        #expect(home.isRechecking && !home.canPresent(id))
        try await waitFor { peer.reads > reads && !home.isRechecking }
        #expect(home.snapshot?.items.first?.expiresAt == deadline)
        #expect(peer.delivered == [id] && peer.posts.count == 1)
        peer.now = deadline
        peer.applicationEvents.post(name: .NSSystemClockDidChange, object: nil)
        #expect(home.snapshot?.items.isEmpty == true && home.snapshot?.conversations.isEmpty == true)
        try await waitFor { home.snapshot?.items.isEmpty == true && !home.isRechecking && peer.delivered.isEmpty }
        #expect(home.snapshot?.conversations.isEmpty == true)
        #expect(await home.resolveNotification(id) == nil)
        #expect(peer.actions == [.delivered] && peer.claims == 1)
    }

    @Test func systemAcceptanceIsNotProofOfDeliveryAndNeverCompletesTheSource() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.submitOnly = true
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.checks >= 2 && !peer.posts.isEmpty }
        let id = try #require(peer.posts.first)
        #expect(peer.actions.isEmpty && home.snapshot?.items.first?.isRead == false)
        peer.delivered.insert(id)
        peer.applicationEvents.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await waitFor { peer.actions == [.delivered] }
        let receipt = try #require(peer.requests.first)
        #expect(receipt.workspaceID == peer.state.workspaceID)
        #expect(receipt.version == peer.state.items.first?.version && receipt.itemID == peer.state.items.first?.id)
        #expect(home.snapshot?.items.first?.isRead == false && peer.claims == 1 && peer.posts == [id])
    }

    @Test func aLateSystemReceiptCannotMigrateToTheNewVersion() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.submitOnly = true
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.checks >= 2 && !peer.posts.isEmpty }
        let id = try #require(peer.posts.first)
        peer.state.items = [.init(id: peer.state.items[0].id, version: "changed", kind: .approval)]
        peer.delivered.insert(id)
        peer.advance()
        home.observe(peer.state.revision)
        try await waitFor { home.snapshot == peer.state && peer.delivered.isEmpty }
        #expect(peer.actions.isEmpty && peer.claims == 1 && peer.posts == [id])
    }

    @Test func anApprovalNoticeReturnsToItsOriginalWaitingTaskWithoutDecidingIt() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        var state = AppState()
        var chat = Chat(title: "Slides", role: .task)
        let input = Message("Prepare slides", role: .user)
        chat.messages = [input]
        var run = RunSummary(title: "Export", chatID: chat.id, inputMessageID: input.id)
        run.status = .waiting
        state.chats = [chat]
        state.tasks = [run]
        let receipt = UUID()
        peer.state.items[0].chatID = chat.id
        peer.state.items[0].taskID = run.id
        peer.state.items[0].receiptID = receipt
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let id = try #require(peer.posts.first)
        let item = try #require(await home.resolveNotification(id))
        #expect(item.sourceTask(in: state)?.inputMessageID == input.id && item.receiptID == receipt)
        #expect(peer.actions == [.delivered, .open] && state.tasks.first?.status == .waiting)
        state.tasks[0].status = .completed
        #expect(item.sourceTask(in: state) == nil)
    }
}

extension HomeAgentClientTests {
    @Test func claimRevisionMayReachTheSubscriberBeforeItsResponse() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.onClaim = { [weak peer, weak home] in
            guard let peer else { return }
            peer.advance()
            home?.observe(peer.state.revision)
        }
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        #expect(peer.claims == 1 && peer.posts.count == 1 && home.snapshot?.items.first?.isRead == false)
    }

    @Test func returningAfterPermissionRevocationRetiresTheBannerAndItsUnopenedTap() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        peer.attach(home)
        defer { home.disconnect() }
        try await waitFor { peer.actions == [.delivered] }
        let id = try #require(peer.posts.first)
        home.queueSelection(id)
        peer.permission = "denied"
        peer.applicationEvents.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await waitFor { home.notificationPermission == "denied" && peer.delivered.isEmpty }
        #expect(!home.canPresent(id))
        await home.resumeSelection()
        #expect(home.pendingSelection == nil && peer.actions == [.delivered])
        #expect(home.snapshot?.items.first?.isRead == false && peer.prompts == 0)
    }
}

extension HomeAgentClientTests {
    /// Commit a structured task list and withhold the POST result while a
    /// newer device projection arrives. Repeated labels cannot identify a page.
    private func delayedList(_ home: HomeAgentClient, _ peer: HomePeer, followUp: Bool = false)
        async throws -> Task<HomeAgentSnapshot, Error> {
        peer.state.settings.notifications = false
        peer.state.scopeQueryVersion = 1
        let caption = "View tasks"
        var thread = HomeAgentConversation()
        if followUp {
            var prior = HomeAgentConversation.Turn(question: caption, answer: "Previous answer")
            prior.scopeQuery = .start(status: .queued, revision: 0)
            thread.turns = [prior]
            peer.state.conversations = [thread]
            peer.state.nextScopeTurns = [thread.id: 0]
        }
        peer.attach(home)
        try await waitFor { home.snapshot == peer.state }
        let id = thread.id
        let workspaceID = peer.state.workspaceID
        let query: HomeScopeQuery = followUp ? .more(turn: 0, revision: peer.state.revision)
            : .start(status: .queued, revision: peer.state.revision)
        let pending = Task { try await home.listTasks(query, conversationID: id, workspaceID: workspaceID, language: "en") }
        try await waitFor { peer.delayedAnswer != nil }
        var saved = HomeAgentConversation.Turn(question: caption, answer: "Saved answer")
        saved.scopeQuery = query
        let cited = try #require(peer.state.items.first)
        saved.itemVersions = [cited.version]
        thread.turns.append(saved)
        peer.state.conversations = [thread]
        peer.advance()
        return pending
    }

    @Test(arguments: [false, true])
    func savedListUsesTheNewerVerifiedProjectionWithoutAnotherRead(followUp: Bool) async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        defer { home.disconnect() }
        let pending = try await delayedList(home, peer, followUp: followUp)
        let response = peer.state
        peer.state.items[0].isRead = true
        peer.advance()
        home.observe(peer.state.revision)
        try await waitFor { home.snapshot == peer.state }
        peer.delayedAnswer?.resume(returning: response)
        let result = try await pending.value
        #expect(result == peer.state && home.snapshot == peer.state)
        #expect(result.conversations.first?.turns.last?.answer == "Saved answer")
        #expect(peer.actions == [.ask] && peer.reads == 2)
    }

    @Test func delayedListSharesTheSubscriptionReaderDuringARevisionBurst() async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        defer { home.disconnect() }
        let pending = try await delayedList(home, peer)
        let response = peer.state
        peer.advance()
        let inFlight = peer.state
        peer.hold = true
        home.observe(inFlight.revision)
        try await waitFor { peer.delayed != nil }
        for _ in 0..<100 {
            peer.advance()
            home.observe(peer.state.revision)
        }
        peer.hold = false
        peer.delayedAnswer?.resume(returning: response)
        await Task.yield()
        #expect(home.isRechecking && home.snapshot?.conversations.isEmpty == true)
        peer.delayed?.resume(returning: inFlight)
        let result = try await pending.value
        #expect(result == peer.state && !home.isRechecking)
        #expect(peer.actions == [.ask] && peer.reads == 3)
    }

    @Test(arguments: ["delete", "revoked", "archive", "samePriorCaption", "differentQuery", "wrongSource"])
    func delayedListCannotRevealOrAcknowledgeAMissingTurn(change: String) async throws {
        let home = HomeAgentClient(events: NotificationCenter()), peer = HomePeer()
        defer { home.disconnect() }
        let pending = try await delayedList(home, peer, followUp: true)
        let response = peer.state
        switch change {
        case "delete": peer.state.conversations = []
        case "revoked": peer.state.items = []
        case "archive": peer.state.conversations[0].archived = true
        case "samePriorCaption": peer.state.conversations[0].turns.removeLast()
        case "differentQuery": peer.state.conversations[0].turns[1].scopeQuery = .start(status: .completed, revision: 1)
        default:
            peer.state.conversations[0].itemID = peer.state.items[0].id
            peer.state.conversations[0].itemVersion = peer.state.items[0].version
        }
        peer.advance()
        home.observe(peer.state.revision)
        try await waitFor { home.snapshot?.revision == peer.state.revision && !home.isRechecking }
        let verified = home.snapshot
        peer.delayedAnswer?.resume(returning: response)
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(home.snapshot == verified && peer.actions == [.ask] && peer.reads == 2)
        if change == "revoked" || change == "delete" { #expect(home.snapshot?.conversations.isEmpty == true) }
    }
}

#if DEBUG
@MainActor
private final class HomeNoticeWindow {
    let reader = HomeAgentReading()
    var navigation = WorkspaceNavigation()
    var activations = 0
    var opened = 0

    func receive(_ item: HomeAgentItem, in workspace: Workspace) {
        if navigation.openHomeNotice(item, home: workspace.home, workspace: workspace.currentWorkspaceID,
                                     reader: reader, ready: workspace.connectionError == nil) { opened += 1 }
    }
}

extension HomeAgentClientTests {
    /// No URLSession is started. The preview peer only supplies the routing
    /// lease. Both device projections use the same in-memory source.
    @Test(arguments: ["withdrawn", "revised", "unchanged", "otherDevice", "otherWorkspace", "signedOut"])
    func notificationTappedDuringInterruptionOnlyOpensTheSameLiveSource(change: String) async throws {
        let peer = HomePeer(), window = HomeNoticeWindow()
        func desktop(_ peer: HomePeer) throws -> Workspace {
            let workspace = Workspace(preview: true)
            let identity = ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53127"),
                credential: .init(token: "synthetic", deviceID: peer.device), requests: ConnectionRequests(revoked: {}))
            let id = peer.state.workspaceID
            workspace.previewPeer(identity, cursor: .init(workspaceID: id, generation: UUID(), position: 0))
            try #require(workspace.currentWorkspaceID == id && workspace.deviceID == peer.device)
            return workspace
        }
        let b = try desktop(peer)
        let id = peer.state.workspaceID
        let delegate = RecordNotifications { window.activations += 1 }
        let key = UUID().uuidString
        var item = HomeAgentItem(id: key, version: "first", kind: .meeting)
        item.eligible = true
        peer.state.items = [item]
        peer.delivered = ["record.keep"]
        window.navigation.show(.compose(.home))
        window.reader.research.question = "My unsent draft"
        let token = NotificationCenter.default.addObserver(forName: HomeAgentClient.selected, object: nil,
                                                            queue: .main) { note in
            guard let target = note.object as? HomeAgentItem, target.id == key else { return }
            MainActor.assumeIsolated { window.receive(target, in: b) }
        }
        let a = HomeAgentClient(events: NotificationCenter())
        defer {
            NotificationCenter.default.removeObserver(token)
            a.disconnect()
            b.home.disconnect()
        }
        peer.attach(b.home)
        delegate.homeConnected(b)
        try await waitFor { peer.actions == [.delivered] }
        let banner = try #require(peer.posts.first)
        #expect(peer.delivered.contains(banner))
        let reads = peer.reads
        b.connectionError = "Simulated interruption"
        #expect(peer.delivered == ["record.keep"] && b.home.snapshot == nil)

        func projectionA() -> HomeAgentSnapshot {
            var next = peer.state
            next.settings.notifications = false
            if !next.items.isEmpty { next.items[0].notificationClaimedHere = false }
            return next
        }
        a.connect(workspaceID: id, deviceID: UUID(), revision: peer.state.revision,
                  api: .init(fetch: { projectionA() }, action: { request in
            try #require(request.action == .dismiss && request.itemID == key && request.version == item.version)
            peer.state.items = []
            peer.advance()
            return projectionA()
        }, claim: { _ in throw CancellationError() }), notices: .disabled)
        try await waitFor { a.snapshot == projectionA() }
        if change == "withdrawn" {
            try await a.perform(.init(workspaceID: id, action: .dismiss, item: item))
        } else if change == "revised" {
            peer.state.items = [.init(id: key, version: "replacement", kind: .meeting)]
            peer.advance()
            a.observe(peer.state.revision)
            try await waitFor { a.snapshot == projectionA() }
        } else if change == "signedOut" {
            b.isConnected = false
        }

        // A queued OS response may arrive after withdrawal. Neither a tap
        // nor a repeated delivery can consult the disconnected projection.
        for _ in 0..<2 {
            #expect(delegate.receiveHomeResponse(banner, action: UNNotificationDefaultActionIdentifier))
            await b.home.resumeSelection()
        }
        #expect(b.home.snapshot == nil && b.home.pendingSelection == nil && !b.home.canPresent(banner))
        #expect(window.activations == 0 && window.opened == 0 && peer.reads == reads)
        #expect(peer.actions == [.delivered] && window.reader.research.question == "My unsent draft")
        if change == "otherDevice" || change == "otherWorkspace" {
            let other = HomePeer()
            if change == "otherDevice" { other.state = peer.state }
            other.state.settings.notifications = false
            let next = try desktop(other)
            other.attach(next.home)
            defer { next.home.disconnect() }
            delegate.homeConnected(next)
            try await waitFor { next.home.snapshot == other.state }
            #expect(next.home.pendingSelection == nil && window.activations == 0 && other.actions.isEmpty)
            return
        }
        b.isConnected = true
        b.connectionError = nil
        peer.delivered.insert(banner)
        peer.attach(b.home)
        delegate.homeConnected(b)
        if change == "signedOut" {
            #expect(b.home.pendingSelection == nil && window.activations == 0)
            return
        }
        try await waitFor { b.home.snapshot == peer.state }
        await b.home.resumeSelection()
        let live = change == "unchanged"
        #expect(window.opened == (live ? 1 : 0))
        #expect(window.navigation.page == .compose(.home) && window.reader.presented == live)
        if live {
            #expect(window.reader.expanded?.matches(item) == true)
            #expect(window.reader.item(in: peer.state)?.version == item.version)
            window.reader.presented = false
            window.reader.overview()
        }
        try await waitFor { peer.delivered == ["record.keep"] }
        #expect(delegate.receiveHomeResponse(banner, action: UNNotificationDefaultActionIdentifier))
        await b.home.resumeSelection()
        #expect(window.navigation.page == .compose(.home) && window.reader.research.question == "My unsent draft")
        #expect(!window.reader.presented && b.home.pendingSelection == nil && window.opened == (live ? 1 : 0))
        let expected: [HomeAgentAction.Action] = live ? [.delivered, .open] : [.delivered]
        #expect(peer.actions == expected)
        #expect(peer.posts == [banner] && peer.claims == 1 && peer.prompts == 0)
    }
}
#endif
