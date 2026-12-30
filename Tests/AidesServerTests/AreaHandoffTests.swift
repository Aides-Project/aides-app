#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

private final class HandoffRunnerBundle: NSObject {}

/// A fresh Calendar installation with two independently activated Areas. The
/// same title and row ID exist in both. Only the destination dataset may change.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct AreaHandoffTests {
    private func activate(_ w: LegacyCalendarFixture, area: UUID, readOnly: Bool) async throws -> UUID {
        let state = await w.f.service.store.snapshot()
        let package = try #require(state.installed?[w.installation.uuidString])
        let intent: CJ = readOnly
            ? .object(["operations": .object(["calendar": .array([.string("list"), .string("agenda")])])])
            : .object([:])
        var request: [String: CJ] = [
            "activationVersion": .int(1), "area": .id(area), "workspaceID": .id(try #require(state.workspaceID)),
            "installation": .id(w.installation), "generation": .id(try #require(package.generation)),
            "version": .string(package.manifest.version), "revision": .int(state.contextRevision ?? 0),
            "presentationVersions": .array(NativePresentation.supported.map(CJ.int)), "intent": intent
        ]
        let preview = try await w.call("activationPreview", request)
        request["digest"] = .string(try #require(preview["digest"]?.stringValue))
        request["requestID"] = .id(UUID())
        try await w.call("activate", request)
        let ready = await w.f.service.store.snapshot()
        return try #require(ready.components.datasets.values.first { $0.area == area }?.id)
    }

    private func notices(_ status: HandoffNotice.Status, in app: AppState, record: AreaHandoffRecord,
                         linked: Bool = true) throws {
        let source = try #require(app.chats.first { $0.id == record.sourceChatID })
        let target = try #require(app.chats.first { $0.id == record.targetChatID })
        let receipt = try #require(source.messages.first { $0.id == record.sourceTaskID }?.handoff)
        let request = try #require(target.messages.first { $0.id == record.targetMessageID }?.handoff)
        #expect(receipt.status == status && request.status == status)
        #expect(!receipt.incoming && receipt.action == nil && receipt.pending == nil && request.incoming)
        if linked {
            #expect(request.action == .shiftEvent)
            #expect(receipt.destination == .init(chat: target.id, message: record.targetMessageID))
            #expect(request.destination == .init(chat: source.id, message: record.sourceMessageID))
        } else {
            #expect(receipt.destination == nil && request.destination == nil && request.action == nil)
        }
        let visible = String(decoding: try JSONEncoder().encode(target.messages), as: UTF8.self)
        for secret in ["项目例会", "14:00", "real-id", record.proposal.source.signature, record.deviceID.uuidString] {
            #expect(!visible.contains(secret))
        }
    }

    @Test(arguments: [false, true], ["inbox", "specified", "readOnly", "revoke", "race"])
    func calendarOwnershipSurvivesRetries(_ reverse: Bool, _ scenario: String) async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        let service = w.f.service, store = service.store
        let sender = reverse ? w.f.peer : w.f.owner
        let reviewer = reverse ? w.f.owner : w.f.peer
        let third = try await service.pair(code: service.host.createInvite(), name: "Peer").deviceID
        let travel = Area(name: "旅行", icon: .airplane, sortOrder: 1)
        let chat = Chat(title: "旅行日程", role: .task, areaID: travel.id)
        let target = Chat(title: "来自其他领域", role: .task, areaID: w.area)
        try await store.update { state in
            state.app.areas.append(travel)
            state.app.chats += [chat, target]
            state.app.settings.defaultModelID = w.f.model.id
            state.revise()
        }
        let work = try await activate(w, area: w.area, readOnly: scenario == "readOnly")
        let local = try await activate(w, area: travel.id, readOnly: false)
        let event = CalendarHandoffTests().event(time: "14:00")
        try await store.update { state in
            state.components.datasets[work]?.records["events"] = [event]
            state.components.datasets[local]?.records["events"] = [event]
            state.revise()
        }
        let before = await store.snapshot()
        let version = try #require(before.components.datasets[work]?.revision)
        let operations = OperationGateway(registry: w.registry)
        let draft = OptionsRequest(chat)
        let search = WorkspaceSearchRequest(workspace: try #require(before.workspaceID), draft: draft,
                                            query: "项目例会", area: w.area, kind: .record)
        let reader = WorkspaceCaller.page(device: sender, draft: draft)
        let results = try await operations.searchWorkspace(search, caller: reader, in: before)
        try #require(results.hits.count == 1)
        let chosen = try #require(results.hits.first?.source)
        #expect(chosen.id == work && chosen.area == w.area && chosen.version == version)
        let body = try await operations.readWorkspace(chosen, caller: reader, in: before)
        #expect(body.contains("项目例会") && body.contains("14:00"))
        let specified = scenario == "specified"
        var selection = TurnSelection(revision: before.contextRevision ?? 0)
        selection.modelID = w.f.model.id
        selection.workspaceSources = [chosen]
        selection.handoffChatID = specified ? target.id : nil
        selection.lookup = true
        selection.areaChange = .shiftEvent(minutes: 30)
        let route = try #require(ChatModelRoute(w.f.model, in: before.app))
        let input = NewMessage(text: specified ? "把这场会议推迟半小时" : "把Coding日历里的项目例会推迟半小时",
                               modelID: w.f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
                               computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                               toolkitMailAccountID: nil, selection: selection,
                               componentLocale: "zh-Hans", expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: chat.id, input: input, deviceID: sender, areaChangeRoute: true)
        let origin = try #require(try await store.claimQueuedReply())
        let pending = await store.snapshot()
        let pin = try #require(pending.context.requests[origin.run.id])
        let direct = try CalendarHandoff(event: event, revision: version, minutes: 30)
        // Even an otherwise valid request at the identically named local
        // binding cannot perform the action on behalf of the owner Area.
        for id in [travel.id, w.area] {
            let binding = try #require(pending.bindings?.first { $0.area == id && $0.kind == .connector })
            await #expect(throws: (any Error).self) {
                _ = try await operations.invokeAgent(store: store, request: pin, binding: binding,
                    operation: "commit", input: direct.commit, host: service.host, requestKey: "forged")
            }
        }
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        try await operations.deliverAreaChange(origin, model: w.f.model, store: store)
        let delivered = await store.snapshot()
        let record = try #require(delivered.handoffs?.records.values.first)
        let task = record.targetTaskID
        #expect((record.targetChatID == target.id) == specified)
        #expect(record.sourceTaskID == origin.run.id && record.deviceID == sender && record.proposal.source == chosen)
        #expect(delivered.agentReceipts(origin.run.id).isEmpty && delivered.context.calls.isEmpty)
        #expect(delivered.components.datasets[work]?.records["events"] == [event])
        #expect(delivered.components.datasets[local]?.records["events"] == [event])
        if scenario == "readOnly" {
            try notices(.needsAuthorization, in: try await service.state(deviceID: reviewer), record: record)
            let route = try #require(ChatModelRoute(w.f.model, in: delivered.app))
            await #expect(throws: (any Error).self) {
                _ = try await service.startHandoff(record.id, input: .init(route: route, approveCloud: false), deviceID: third)
            }
            let blocked = await store.snapshot()
            #expect(blocked.components.settings == before.components.settings && blocked.runs.count == 1)
            #expect(blocked.components.datasets[work]?.records["events"] == [event])
            #expect(try await store.claimQueuedReply() == nil)
            return
        }
        let claim = try #require(try await store.claimQueuedReply())
        try #require(claim.run.id == task && claim.run.handoffID == record.id)
        let current = await store.snapshot()
        await #expect(throws: (any Error).self) {
            _ = try await operations.calendarHandoff(claim: claim, in: current, dataset: work)
        }
        let runner = Bundle(for: HandoffRunnerBundle.self).bundleURL.deletingLastPathComponent()
            .appending(path: "AidesComponentRunner")
        let outcome = try await AreaHandoffExecution.run(claim, gateway: gateway, registry: w.registry,
                                                         delivery: .init(testRunnerURL: runner))
        try #require(outcome == .waiting)
        for device in [sender, reviewer, third] {
            try notices(.awaitingApproval, in: try await service.bootstrap(deviceID: device).state, record: record)
        }
        let detail = try await service.operationDetails(task, device: reviewer)
        let review = try #require(detail.componentReview)
        #expect(review["review"]?["operation"] == .string("commit"))
        #expect(review["review"]?["target"]?.text.contains(direct.preview) == true)
        let vote = OperationDecision(id: try review.identifier("operationID"), fingerprint: try review.field("digest"),
                                     sequence: try #require(detail.sequence), approve: true)
        if scenario == "revoke" {
            _ = try await service.revoke(sender, deviceID: third)
            await #expect(throws: (any Error).self) { _ = try await service.decide(task, input: vote, device: reviewer) }
            await #expect(throws: (any Error).self) { _ = try await service.bootstrap(deviceID: sender) }
            try notices(.cancelled, in: try await service.state(deviceID: reviewer), record: record, linked: false)
            let blocked = await store.snapshot()
            #expect(blocked.components.datasets[work]?.records["events"] == [event])
            #expect(blocked.components.datasets[local]?.records["events"] == [event])
            #expect(try await store.claimQueuedReply() == nil)
            return
        }
        let cursor = try await service.bootstrap(deviceID: sender).cursor
        if scenario == "race" {
            let winners = await withTaskGroup(of: Bool.self) { group in
                for id in [third, reviewer] {
                    group.addTask { (try? await service.decide(task, input: vote, device: id)) != nil }
                }
                return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
            }
            #expect(winners == 1)
        } else {
            _ = try await service.decide(task, input: vote, device: reviewer)
        }
        let resume = try #require(try await store.claimQueuedReply())
        try #require(resume.run.id == task && resume.owner != claim.owner)
        let resumed = AgentRuntime(resume, gateway: gateway, notifications: ReplyNotifications(), registry: w.registry)
        try #require(await resumed.run() == .completed)
        // Lost response: replay the original submission and decision. Neither
        // is permission to enqueue a new operation or reuse a stale source.
        // The receipt is bound to the explicit change endpoint. A bare
        // message must not reinterpret it as a general-purpose reference.
        do {
            _ = try await service.message(in: chat.id, input: input, deviceID: sender)
            Issue.record("An ordinary message accepted a signed Area change")
        } catch let rejection as Abort {
            #expect(rejection.status == .badRequest)
        }
        _ = try await service.message(in: chat.id, input: input, deviceID: sender, areaChangeRoute: true)
        await #expect(throws: (any Error).self) { _ = try await service.decide(task, input: vote, device: third) }
        let changes = try await service.changes(after: cursor, deviceID: sender, timeout: .zero)
        #expect(changes.commits.last?.invalidate == true)
        let final = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
        #expect(final.handoffs?.records.count == 1 && final.runs.count == 2)
        #expect(final.handoffs?.records[record.id]?.receipt == vote.id)
        #expect(final.agentReceipts(origin.run.id).isEmpty && final.agentReceipts(task).count == 1)
        #expect(final.components.receipts[vote.id]?["status"] == .string("ok") && final.context.calls.isEmpty)
        #expect(final.components.datasets[local]?.records["events"] == [event])
        #expect(final.components.datasets[local]?.revision == before.components.datasets[local]?.revision)
        #expect(final.components.datasets[work]?.revision == version + 1)
        let events = try #require(final.components.datasets[work]?.records["events"])
        #expect(events.count == 1 && events.first?["time"] == .string("14:30") && events.first?["version"] == .int(8))
        #expect(final.app.chats.first { $0.id == chat.id }?.messages.count == 2)
        #expect(final.app.chats.first { $0.id == record.targetChatID }?.messages.count == 2)
        for device in [sender, reviewer, third] {
            try notices(.completed, in: try await service.bootstrap(deviceID: device).state, record: record)
            await #expect(throws: (any Error).self) {
                _ = try await operations.readWorkspace(chosen, caller: .page(device: device, draft: draft), in: final)
            }
        }
        #expect(try await store.claimQueuedReply() == nil)
    }
}
#endif
