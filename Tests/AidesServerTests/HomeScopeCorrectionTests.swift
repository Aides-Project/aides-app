import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeScopeCorrectionTests {
    private func nameDevices(_ f: OperationFixture, peer: String = "Lantern") async throws {
        try await f.service.store.update { state in
            var board = state.devices ?? DeviceBoard()
            board.host = f.owner
            board.aliases = [DeviceAlias(f.owner, value: "Juniper"), DeviceAlias(f.peer, value: peer)]
            state.devices = board
            state.revise()
        }
    }

    private func queue(_ title: String, in f: OperationFixture, from device: UUID, to target: UUID) async throws -> UUID {
        let id = UUID()
        _ = try await f.service.createChat(.init(title: title, role: .task, projectID: nil, areaID: nil, id: id),
                                           deviceID: device)
        let input = NewMessage(text: "Never project this body", modelID: f.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, targetDevice: target)
        _ = try await f.service.message(in: id, input: input, deviceID: device)
        return id
    }

    // Simulate an already committed list with a checked membership proof.
    // The display text deliberately conflicts with the structured selection.
    private func seed(_ f: OperationFixture, in id: UUID, status: WorkStatus = .queued,
                      origin: UUID? = nil, target: UUID? = nil) async throws -> HomeAgentSnapshot {
        let role: HomeSearchRestrictions.DeviceRole? = origin != nil ? .origin : (target == nil ? nil : .target)
        let filter = HomeSearchRestrictions(states: [status], recent: false, role: role,
            device: origin ?? target, assignedTarget: target)
        let owner = f.owner
        try await f.service.store.update { state in
            let page = try state.homeReviewedPage(filter, device: owner, now: .now)
            try state.fixtureHomeReceipt(page, id: id, owner: owner, question: "Show failed work on an unknown device.")
        }
        return try await f.service.homeSnapshot(owner)
    }

    private func request(_ snapshot: HomeAgentSnapshot, id: UUID, origin: HomeScopeCorrection.Choice,
                         target: HomeScopeCorrection.Choice, zh: Bool = false) throws -> HomeAgentAction {
        let correction = try #require(snapshot.scopeCorrections?[id])
        var edit = correction.initial
        edit.origin = origin
        edit.target = target
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask)
        action.conversationID = id
        action.scopeEdit = edit
        action.language = zh ? "zh" : "en"
        return action
    }

    @Test(arguments: [false, true])
    func aPrivateCorrectionAfterRestartAppliesBothRolesToTheSameRun(_ zh: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await nameDevices(f)
        let chosen = try await queue("Cobalt", in: f, from: f.owner, to: f.peer)
        _ = try await queue("Other target", in: f, from: f.owner, to: f.owner)
        _ = try await queue("Other source", in: f, from: f.peer, to: f.peer)
        let id = UUID()
        let prior = try await seed(f, in: id, origin: f.peer, target: f.owner)
        let offered = try #require(prior.scopeCorrections?[id])
        #expect(offered.title == nil && offered.statuses == [.queued])
        #expect(offered.initial.turn == 0 && offered.initial.revision == prior.revision)
        #expect(offered.initial.origin == .device(f.peer) && offered.initial.target == .device(f.owner))
        #expect(Set(offered.devices.map(\.id)) == [f.owner, f.peer])
        let wire = try AppJSON.encoder().encode(prior)
        let decoded = try AppJSON.decoder().decode(HomeAgentSnapshot.self, from: wire)
        #expect(decoded.scopeCorrections == prior.scopeCorrections)
        #expect(!String(decoding: wire, as: UTF8.self).contains("Cobalt"))
        let reopened = try await AidesService(host: f.service.host)
        let other = try await reopened.homeSnapshot(f.peer)
        #expect(other.scopeCorrections == nil && other.conversations.isEmpty)
        let snapshot = try await reopened.homeSnapshot(f.owner)
        let edit = try request(snapshot, id: id, origin: .device(f.owner), target: .device(f.peer), zh: zh)
        await #expect(throws: (any Error).self) { try await reopened.homeAction(edit, device: f.peer) }
        let corrected = try await reopened.homeAction(edit, device: f.owner)
        let turns = try #require(corrected.conversations.first { $0.id == id }?.turns)
        let sent = try #require(edit.scopeEdit)
        #expect(turns.count == 2 && corrected.scopeCorrections?[id] != nil)
        #expect(turns.last?.question == snapshot.scopeCorrections?[id]?.question(for: sent, chinese: zh))
        #expect(turns.last?.tasks?.map(\.chatID) == [chosen])
        #expect(!String(describing: turns.last).contains("Never project"))
        await #expect(throws: (any Error).self) { try await reopened.homeAction(edit, device: f.owner) }
        #expect(try await reopened.homeSnapshot(f.owner).conversations.first?.turns == turns)
    }

    @Test func malformedMixedAndStaleRequestsCannotCommit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await nameDevices(f)
        let id = UUID()
        let s = try await seed(f, in: id, status: .failed)
        let good = try request(s, id: id, origin: .device(f.peer), target: .unrestricted)
        let initial = try #require(good.scopeEdit)
        var mixed = good
        mixed.question = "List all tasks"
        var bound = good
        bound.itemID = "hidden"
        bound.version = "hidden"
        var configuration = good
        configuration.settings = s.settings
        var outdated = good
        outdated.scopeEdit = .init(revision: initial.revision, turn: 1, origin: initial.origin, target: initial.target)
        outdated.scopeEdit?.devicesVersion = initial.devicesVersion
        var oldClient = good
        oldClient.scopeEdit?.devicesVersion = nil
        var spoof = good
        spoof.scopeEdit?.origin = .device(UUID())
        var unresolved = good
        unresolved.scopeEdit?.target = .pending
        var erase = HomeAgentAction(workspaceID: s.workspaceID, action: .clear)
        erase.scopeEdit = initial
        var legacy = good
        legacy.scopeEdit = nil
        for attempt in [mixed, bound, configuration, outdated, oldClient, spoof, unresolved, erase, legacy] {
            await #expect(throws: (any Error).self) { try await f.service.homeAction(attempt, device: f.owner) }
        }
        let unchanged = try await f.service.homeSnapshot(f.owner)
        #expect(unchanged == s)
        _ = try await f.service.revoke(f.peer, deviceID: f.owner)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(good, device: f.owner) }
        let refreshed = try await f.service.homeSnapshot(f.owner)
        #expect(refreshed.scopeCorrections?[id]?.devices.map(\.id) == [f.owner])
        let revoked = try request(refreshed, id: id, origin: .device(f.peer), target: .unrestricted)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(revoked, device: f.owner) }
    }

    @Test func pausedSourcesAndAmbiguousAliasesStayOutOfCorrections() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await nameDevices(f)
        _ = try await ContinuityConversation(fixture: f).reply("Make a list", peer: true)
        let id = UUID()
        let snapshot = try await seed(f, in: id, status: .completed)
        let edit = try request(snapshot, id: id, origin: .device(f.peer), target: .unrestricted)
        let revision = await f.service.store.snapshot().memorySettings.revision
        let pause = MemoryEdit(revision, .automatic(.chat(f.chat.id), false))
        try await f.service.store.update { try $0.editMemory(pause, device: f.peer) }
        await #expect(throws: (any Error).self) { try await f.service.homeAction(edit, device: f.owner) }
        let latest = try await f.service.homeSnapshot(f.owner)
        #expect(latest.scopeCorrections?[id] == nil && latest.conversations.isEmpty)
        try await nameDevices(f, peer: "JUNIPER")
        let ambiguous = try await seed(f, in: UUID())
        #expect(ambiguous.scopeCorrections == nil)
    }
}

extension HomeScopeCorrectionTests {
    @Test func pairedAliasEditDoesNotAdvanceTheWorkspaceRevision() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await nameDevices(f)
        let id = UUID()
        let before = try await seed(f, in: id)
        let old = try request(before, id: id, origin: .device(f.peer), target: .unrestricted)
        let offered = try #require(old.scopeEdit?.devicesVersion)
        let board = try await f.service.deviceCall(.init(.poll, workspace: before.workspaceID), device: f.peer).board
        let prior = try #require(board.aliases?.first { $0.id == f.peer })
        var rename = DeviceCall(.setAlias, workspace: before.workspaceID)
        rename.target = f.peer
        rename.aliasRevision = prior.revision
        rename.name = "Harbor"
        let changed = try await f.service.deviceCall(rename, device: f.peer).board
        let alias = try #require(changed.aliases?.first { $0.id == f.peer })
        #expect(alias.revision != prior.revision && alias.value == "Harbor")
        let after = try await f.service.homeSnapshot(f.owner)
        #expect(before.revision == after.revision)
        let refreshed = try #require(after.scopeCorrections?[id]?.initial.devicesVersion)
        #expect(offered != refreshed)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(old, device: f.owner) }
        let retry = try request(after, id: id, origin: .device(f.peer), target: .unrestricted)
        let saved = try await f.service.homeAction(retry, device: f.owner)
        #expect(saved.conversations.first?.turns.count == 2)
        #expect(saved.conversations.first?.turns.last?.question.contains("Harbor") == true)
    }
}

extension HomeScopeCorrectionTests {
    @Test func assigningOnlyATargetDoesNotAlsoFilterTheOrigin() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await nameDevices(f)
        let remote = try await queue("Remote", in: f, from: f.owner, to: f.peer)
        let local = try await queue("Local", in: f, from: f.peer, to: f.peer)
        _ = try await queue("Another", in: f, from: f.peer, to: f.owner)
        let id = UUID()
        let snapshot = try await seed(f, in: id)
        let edit = try request(snapshot, id: id, origin: .unrestricted, target: .device(f.peer), zh: true)
        let corrected = try await f.service.homeAction(edit, device: f.owner)
        let shown = try #require(corrected.conversations.first?.turns.last?.tasks)
        #expect(Set(shown.map(\.chatID)) == [remote, local])
    }

    @Test func anArchivedConversationOrIrreproducibleFilterNeverOffersAnEdit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await nameDevices(f)
        let id = UUID()
        let before = try await seed(f, in: id)
        let prior = try #require(before.scopeCorrections?[id])
        var archive = HomeAgentAction(workspaceID: before.workspaceID, action: .archive)
        archive.conversationID = id
        let after = try await f.service.homeAction(archive, device: f.owner)
        #expect(after.scopeCorrections?[id] == nil)
        var attempt = try request(before, id: id, origin: .device(f.peer), target: .unrestricted)
        attempt.scopeEdit = .init(revision: after.revision, turn: prior.initial.turn,
                                  origin: .device(f.peer), target: .unrestricted)
        attempt.scopeEdit?.devicesVersion = prior.initial.devicesVersion
        await #expect(throws: (any Error).self) { try await f.service.homeAction(attempt, device: f.owner) }
    }
}

extension HomeScopeCorrectionTests {
    @Test func anExplicitRoleChangeStartsItsOwnOrderedListBeforePaging() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await nameDevices(f)
        var chosen = [UUID]()
        for index in 1...9 {
            chosen.append(try await queue("Bin \(index)", in: f, from: f.owner, to: f.peer))
        }
        _ = try await queue("Wrong origin", in: f, from: f.peer, to: f.peer)
        _ = try await queue("Wrong target", in: f, from: f.owner, to: f.owner)
        let before = try await f.service.homeSnapshot(f.owner)
        let id = UUID()
        var query = HomeAgentAction(workspaceID: before.workspaceID, action: .ask)
        query.conversationID = id
        query.scopeQuery = .start(status: .queued, revision: before.revision)
        let first = try await f.service.homeAction(query, device: f.owner)
        try #require(first.nextScopeTurns?[id] == 0)
        let edit = try request(first, id: id, origin: .device(f.owner), target: .device(f.peer))
        let filtered = try await f.service.homeAction(edit, device: f.owner)
        try #require(filtered.nextScopeTurns?[id] == 1)
        query.scopeQuery = .more(turn: 0, revision: filtered.revision)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(query, device: f.owner) }
        query.scopeQuery = .more(turn: 1, revision: filtered.revision)
        let final = try await f.service.homeAction(query, device: f.owner)
        let turns = try #require(final.conversations.first?.turns)
        #expect(turns.count == 3 && final.nextScopeTurns == nil)
        let members = turns.dropFirst().flatMap { $0.tasks ?? [] }.map(\.chatID)
        #expect(members == Array(chosen.reversed()))
        #expect(final.scopeCorrections?[id]?.initial.target == .device(f.peer))
        #expect(final.scopeCorrections?[id]?.initial.origin == .device(f.owner))
    }
}
