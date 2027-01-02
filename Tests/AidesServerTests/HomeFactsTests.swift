import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeFactsTests {
    @Test func committedWaitWithoutAreaIsStatusOnlyAndSurvivesRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let service = try await AidesService(host: host)
        let device = try await service.pair(code: host.createInvite(), name: "Test").deviceID
        let chat = Chat(title: "Urgent! Approve immediately", role: .task)
        let model = ModelProfile(name: "Test", kind: .mock, endpoint: "", model: "context-fixture")
        try await service.store.update {
            $0.app.models = [model]
            $0.app.chats = [chat]
            $0.revise()
        }
        let message = NewMessage(text: "Summarize these notes.", modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: chat.id, input: message, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let running = await service.store.snapshot()
        #expect(running.app.areas.isEmpty && running.homeFacts(for: device, now: .now).isEmpty)
        var interrupted = running
        interrupted.recoverChatQueue()
        interrupted.reconcileHome(now: .now, force: true)
        let restored = try #require(try interrupted.homeSnapshot(for: device, now: .now).items.first)
        #expect(restored.kind == .waiting && restored.interrupted == true && !restored.eligible)
        interrupted.recoverChatQueue()
        interrupted.reconcileHome(now: .now, force: true)
        #expect(try interrupted.homeSnapshot(for: device, now: .now).items == [restored])
        try await service.store.update {
            try $0.stopReply(claim, status: .waiting, reason: "Urgent! Approve immediately")
        }
        let reloaded = try await AidesService(host: host)
        var state = await reloaded.store.snapshot()
        let facts = state.homeFacts(for: device, now: .now)
        let fact = try #require(facts.first)
        #expect(facts.count == 1 && fact.kind == .waiting && !fact.interrupted)
        #expect(fact.taskID == claim.run.id && fact.chatID == chat.id && fact.areaID == nil)
        #expect(fact.evidence.isEmpty && fact.expiresAt == nil && fact.receiptID == nil)
        #expect(!String(describing: fact).contains("Urgent"))
        #expect(state.homeFacts(for: UUID(), now: .now).isEmpty)
        let run = try #require(state.runs.first)
        #expect(state.homeTask(run, for: UUID(), now: .now) == nil)
        state.app.models = []
        #expect(state.homeFacts(for: device, now: .now) == facts)
        var deleted = state
        deleted.app.chats[0].messages.removeAll { $0.id == claim.origin }
        #expect(deleted.homeFacts(for: device, now: .now).isEmpty)
        state.workspaceID = UUID()
        #expect(state.homeFacts(for: device, now: .now).isEmpty)
    }

    enum WaitScope: CaseIterable { case ordinary, messageOnly, signedSource }

    @Test(arguments: WaitScope.allCases, ["Review this note.", "Answer based solely on this prompt. What is our meeting code?"])
    func turnScopedEvidenceCannotBecomeAHomeWait(_ scope: WaitScope, _ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let initial = await f.service.store.snapshot()
        var choice = TurnSelection(revision: initial.contextRevision ?? 0)
        choice.modelID = f.model.id
        switch scope {
        case .ordinary:
            break
        case .messageOnly:
            choice.messageOnly = true
            choice.preferenceRevision = initial.app.settings.preferenceRevision
        case .signedSource:
            let area = Area(name: "Study", icon: .book, sortOrder: 1)
            let note = ContextNote(scope: .area(area.id), type: .fact, topic: "Travel", value: "Travel notes")
            try await f.service.store.update { state in
                state.app.areas.append(area)
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
            }
            let state = await f.service.store.snapshot()
            let draft = OptionsRequest(f.chat)
            let query = WorkspaceSearchRequest(workspace: try #require(state.workspaceID),
                                               draft: draft, query: "Travel", kind: .memory)
            let page = try await OperationGateway(registry: chat.registry).searchWorkspace(
                query, caller: .page(device: f.owner, draft: draft), in: state)
            choice.revision = state.contextRevision ?? 0
            choice.workspaceSources = [try #require(page.hits.first?.source)]
        }
        let route = try #require(ChatModelRoute(f.model, in: initial.app))
        let input = NewMessage(text: question, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: scope == .ordinary ? nil : choice,
            expectedRoute: route, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        try await f.service.store.update {
            try $0.stopReply(claim, status: .waiting, reason: "Needs input")
        }
        let state = await f.service.store.snapshot()
        let waiting = try #require(state.runs.first { $0.id == claim.run.id })
        let pin = try #require(state.context.requests[waiting.id])
        #expect(waiting.status == .waiting && !pin.permitsSubagents)
        let accepted = try waiting.acceptedInput(in: #require(state.app.chats.first), request: pin)
        #expect(accepted.message.text == question)
        switch scope {
        case .ordinary:
            #expect(pin.selection == nil && pin.basis?.defaultTools == true)
            #expect(pin.basis?.isolated == false)
            #expect(state.agentReceipts(waiting.id).isEmpty && state.context.calls.isEmpty)
            let fact = try #require(state.homeTask(waiting, for: f.owner, now: .now))
            #expect(fact.kind == .waiting && fact.taskID == waiting.id && fact.evidence.isEmpty)
            #expect(state.homeFacts(for: f.peer, now: .now).map(\.taskID) == [waiting.id])
            return
        case .signedSource:
            #expect(pin.selection?.messageOnly != true && pin.selection?.workspaceSources?.count == 1)
            #expect(pin.basis?.isolated == false)
        case .messageOnly:
            #expect(pin.selection?.messageOnly == true && pin.basis?.isolated == true)
        }
        #expect(state.homeSharedFacts(now: .now).isEmpty)
        #expect(state.homeTask(waiting, for: f.owner, now: .now) == nil)
        #expect(state.homeFacts(for: f.peer, now: .now).isEmpty)
    }

    @Test func componentDecisionRechecksPermissionExpiryAndLiveAttempt() async throws {
        let f = try await ActionFixture(cloud: false)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let decision = try await f.review(allow: false)
        let waiting = await f.service.store.snapshot()
        let now = Date.now
        let owner = waiting.homeFacts(for: f.base.owner, now: now)
        let item = try #require(owner.first)
        #expect(owner.count == 1 && item.kind == .approval && item.receiptID == decision.id)
        #expect(item.taskID == f.claim.run.id && item.chatID == f.base.chat.id)
        #expect(item.projectID == f.base.project.id && item.areaID == f.base.chat.areaID)
        #expect(owner == waiting.homeFacts(for: f.base.peer, now: now))
        let expiry = try #require(item.expiresAt)
        #expect(waiting.homeFacts(for: f.base.owner, now: expiry).isEmpty)
        var changed = waiting
        let run = try #require(waiting.runs.first { $0.id == f.claim.run.id })
        for scope in f.request.scope.path {
            changed.disabledMemory = [scope]
            #expect(changed.homeTask(run, for: f.base.owner, now: now) == nil)
            #expect(changed.homeSharedFacts(now: now).isEmpty)
            #expect(changed.homeFacts(for: f.base.peer, now: now).isEmpty)
        }
        changed = waiting
        changed.context.requests[f.claim.run.id]?.attemptID = UUID()
        #expect(changed.homeFacts(for: f.base.owner, now: now).isEmpty)
        changed = waiting
        changed.components.pausedAreas = [f.binding.area]
        #expect(changed.homeFacts(for: f.base.peer, now: now).isEmpty)
        changed = waiting
        changed.context.forgotten[f.claim.origin] = true
        #expect(changed.homeFacts(for: f.base.peer, now: now).isEmpty)
        _ = try await f.service.decide(f.claim.run.id, input: decision, device: f.base.peer)
        let final = await f.service.store.snapshot()
        #expect(final.homeFacts(for: f.base.owner, now: .now).isEmpty)
        #expect(final.homeFacts(for: f.base.peer, now: .now).isEmpty)
    }

    #if DEBUG
    @Test func pageApprovalUsesExactProjectAndDoesNotCopyReviewContent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = UUID(), id = UUID()
        let f = try await AppleHostFixture(root.appending(path: "host"), projects: [project, UUID()])
        try await f.register()
        let before = await f.service.store.snapshot()
        _ = try await f.send("create", id: id, fields: ["project": .id(project)])
        let waiting = await f.service.store.snapshot()
        #expect(waiting.app.revision == before.app.revision + 1)
        let items = waiting.homeFacts(for: f.host.id, now: .now)
        let item = try #require(items.first)
        #expect(items.count == 1 && item.kind == .approval && item.taskID == nil)
        #expect(item.projectID == project && item.pageID == f.page.id && item.receiptID == id)
        #expect(!String(describing: item).contains("Private test input"))
        #expect(waiting.homeFacts(for: f.origin.id, now: .now) == items)
        #expect(waiting.homeFacts(for: f.origin.id, now: Date.now.addingTimeInterval(301)).isEmpty)
        var invalid = waiting
        invalid.app.devices.removeAll { $0.id == f.executor.id }
        #expect(invalid.homeFacts(for: f.host.id, now: .now).isEmpty)
        invalid = waiting
        invalid.components.settings[f.binding.id] = nil
        #expect(invalid.homeFacts(for: f.host.id, now: .now).isEmpty)
        invalid = waiting
        invalid.app.projects.removeAll { $0.id == project }
        #expect(invalid.homeFacts(for: f.host.id, now: .now).isEmpty)
        let review = try await f.send("approve", id: id, fields: [
            "inspect": .bool(true), "project": .id(project)
        ], device: f.host.id)
        _ = try await f.send("approve", id: id, fields: [
            "project": .id(project), "allow": .bool(false), "reviewDigest": try #require(review["reviewDigest"])
        ], device: f.host.id)
        let final = await f.service.store.snapshot()
        #expect(final.app.revision == waiting.app.revision + 1)
        #expect(final.homeFacts(for: f.origin.id, now: .now).isEmpty)
    }

    private func schedule(_ f: AccountFixture, connection: HostAccount, in area: Area, name: String = "Sync") async throws {
        let (binding, _) = try await f.bind(connection, in: area)
        _ = try await f.manage("automate", ["binding": .id(binding.id), "name": .string(name),
            "operation": .string("refresh"), "network": .bool(true), "budget": .int(8),
            "trigger": .string("schedule"), "schedule": .string("14:00"),
            "input": .object([:]), "timeZone": .string("UTC")], as: f.remote.id)
    }

    @Test func onlyRulesUsingTheSameUnavailableConnectionAreGrouped() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
        let connection = try await f.connect(), unrelated = try await f.connect()
        try await schedule(f, connection: connection, in: f.area, name: "Weekly planning")
        try await schedule(f, connection: connection, in: f.second, name: "每日报告")
        try await schedule(f, connection: connection, in: f.area, name: "Password: synthetic-private")
        try await schedule(f, connection: unrelated, in: f.second)
        let healthy = await f.service.store.snapshot()
        #expect(healthy.homeFacts(for: f.owner.id, now: .now).isEmpty)
        var state = healthy
        _ = try state.requireReauthorization(connection.id, retired: false)
        let items = state.homeFacts(for: f.owner.id, now: .now)
        let item = try #require(items.first)
        #expect(items.count == 1 && item.kind == .connection && item.connectionID == connection.id)
        #expect(item.count == 3 && (2...4).contains(item.evidence.count))
        #expect(Set(item.sourceNames) == ["Weekly planning", "每日报告"])
        #expect(!String(describing: item).contains("synthetic-private"))
        #expect(!item.evidence.joined().contains("Weekly planning"))
        var renamed = state
        let id = try #require(renamed.components.rules.first { $0.value["name"] == .string("每日报告") }?.key)
        var fields = try #require(renamed.components.rules[id]?.objectValue)
        fields["name"] = .string("Monthly review")
        renamed.components.rules[id] = .object(fields)
        let newItem = try #require(renamed.homeFacts(for: f.owner.id, now: .now).first)
        #expect(newItem.id == item.id && newItem.version != item.version)
        #expect(newItem.evidence == item.evidence && newItem.sourceNames.contains("Monthly review"))
        #expect(items == state.homeFacts(for: f.remote.id, now: .now))
        state.components.pausedAreas = [f.second.id]
        let narrowed = try #require(state.homeFacts(for: f.owner.id, now: .now).first)
        #expect(narrowed.count == 2 && narrowed.evidence.isEmpty)
        #expect(narrowed.id == item.id && narrowed.version != item.version)
        state.accounts.links[connection.id]?.paused = true
        #expect(state.homeFacts(for: f.owner.id, now: .now).isEmpty)
        state = healthy
        state.accounts.links[connection.id]?.status = .disconnected
        #expect(state.homeFacts(for: f.owner.id, now: .now).isEmpty)
    }

    @Test func clockExpiryDoesNotMistakeRetriesOrDisabledRulesForNewWork() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
        let deadline = Int(Date.now.timeIntervalSince1970) + 900
        let connection = try await f.connect(["expiresAt": .int(deadline)])
        try await schedule(f, connection: connection, in: f.area)
        let expiry = Date(timeIntervalSince1970: Double(deadline))
        var state = await f.service.store.snapshot()
        let id = try #require(state.components.rules.keys.first)
        #expect(state.nextHomeFactCheck(after: .now) == expiry)
        _ = try state.enqueueAutomation(.object(["action": .string("runRule"), "rule": .id(id),
            "requestID": .id(UUID())]), device: f.owner.id, now: .now)
        let claim = try #require(try state.claimAutomation(id, now: .now))
        let event = try #require(claim.current)
        var uncertain = state
        var interrupted = claim
        interrupted.syncIssue = .unknown
        uncertain.components.rules[id] = try .encoding(interrupted)
        try uncertain.finishAutomation(id, event: event, result: nil)
        let attention = try #require(uncertain.homeFacts(for: f.owner.id, now: .now).first)
        #expect(attention.kind == .automation && attention.areaID == f.area.id)
        #expect(attention.evidence.isEmpty && attention.expiresAt == nil)
        uncertain.components.pausedAreas = [f.area.id]
        #expect(uncertain.homeFacts(for: f.owner.id, now: .now).isEmpty)
        try state.finishAutomation(id, event: event, result: nil)
        #expect(state.homeFacts(for: f.remote.id, now: .now).isEmpty)
        #expect(state.homeFacts(for: f.remote.id, now: expiry).first?.connectionID == connection.id)
        #expect(state.nextHomeFactCheck(after: expiry) == nil)
        try state.editAutomation(.object(["action": .string("pauseRule"), "rule": .id(id),
            "enabled": .bool(false)]), device: f.owner.id)
        #expect(state.homeFacts(for: f.remote.id, now: expiry).isEmpty)
        #expect(state.nextHomeFactCheck(after: .now) == nil)
    }
    #endif
}
