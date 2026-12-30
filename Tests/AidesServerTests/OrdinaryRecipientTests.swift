#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Synchronization
import struct Vapor.Abort

@Suite(.serialized)
struct OrdinaryRecipientTests {
    private static let final = "送入负责汇总的模型之前，请先遮去附记。"
    private static let assistant = "助手拿到的输入不能含这串标记。"
    private static let planning = "Blank out my memo in the planning prompt."
    private static let material = "请核对总价。附记 Amber928。" + LocalProcessingBoundaryTests.material

    private static let instructions = [final, assistant, planning, "请翻译「" + assistant + "」",
                                       "请在最后的回答里遮去附记。", "Do not place an order."]

    @Test(arguments: instructions, [false, true])
    func onlyTheReviewedMessageCanBeSharedLocally(_ instruction: String, _ share: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let text = Self.material + "\n" + instruction
        let claim: ClaimedReply
        if share {
            claim = try await f.submitSharedSubagentQuestion(text)
        } else {
            claim = try await ContinuityConversation(fixture: f).submit(text)
        }
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(pin.permitsSubagents == share && state.context.calls.isEmpty)
        if share {
            try pin.checkTeamInput(text, local: true)
            #expect(throws: Abort.self) { try pin.checkTeamInput(text + "!", local: true) }
        } else {
            #expect(pin.basis?.subagentVersion == nil)
            #expect(throws: StorageError.self) { try pin.checkTeamInput(text, local: true) }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [SubagentFixture.Route.subscription, .openai])
    func directAndSharedRoutesHonorTheSelectedAudience(_ route: SubagentFixture.Route) async throws {
        for instruction in [Self.final, Self.assistant, Self.planning] {
            let text = instruction + "\n" + Self.material
            let report = try await SubagentFixture.observe(text, grants: "none", solo: true, clock: .init(),
                billing: route, noLookup: true) { data, _ in
                let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let rules = try #require(body["instructions"] as? String)
                #expect(!rules.contains("\"spawn\""))
                #expect(String(decoding: data, as: UTF8.self).contains("Amber928"))
                if Flagship.Frame.isLookup(rules) { return .text(#"{"action":"answer"}"#) }
                return .text("Direct reply.")
            }
            #expect(report.calls.map(\.purpose) == [.lookup, .reply] && report.calls.allSatisfy { $0.subagent == nil })
            #expect(report.receipts.isEmpty && report.events.allSatisfy { $0.subagents == nil })
            #expect(report.status == .completed && report.answer == "Direct reply.")
            try await RealComponentFixture.isolated(syntheticSubscription: route == .subscription,
                                                     syntheticResponses: route == .openai) { f in
                let (claim, _, _) = try await SubagentFixture.submit(text, fixture: f, grants: "none", billing: route)
                let state = await f.service.store.snapshot()
                let pin = try #require(state.context.requests[claim.run.id])
                #expect(pin.permitsSubagents && state.context.calls.isEmpty)
                try pin.checkTeamInput(text, local: false)
                #expect(throws: Abort.self) { try pin.checkTeamInput(text + "!", local: false) }
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func disablingDelegationAloneStillAllowsARealRead() async throws {
        let proposed = Mutex(false)
        let sourceRevision = Mutex<Int?>(nil)
        let report = try await SubagentFixture.run("只查任务中题为「Pine」的记录的状态。", grants: "tasks", solo: true,
            setup: { fixture, _ in
                let snapshot = await fixture.service.store.snapshot()
                let datasets = snapshot.components.datasets.values.filter { $0.records["tasks"] != nil }
                try #require(datasets.count == 1)
                let revision = try #require(datasets.first?.revision)
                sourceRevision.withLock { $0 = revision }
            }) { data in
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = data
            let frame = try Flagship.Frame(request)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(body["instructions"] as? String)
            #expect(!rules.contains("\"spawn\""))
            let refs = frame.blocks.filter { $0.kind == .reference }
            if Flagship.Frame.isLookup(rules) {
                try #require(refs.isEmpty)
                if proposed.withLock({ value in defer { value = true }; return value }) {
                    return #"{"action":"answer"}"#
                }
                try #require(frame.reads.count == 2)
                #expect(frame.reads.contains { $0.name.contains("Notes") })
                let read = try #require(frame.reads.first { $0.name.contains("Tasks") })
                #expect(read.name.contains("Tasks"))
                return #"{"requests":[{"op":"read_operation","handle":"\#(read.handle)","input":{"filter":{"title":"Pine"},"limit":1},"column":"status"}]}"#
            }
            try #require(refs.count == 1)
            let receipt = try JSONDecoder().decode(ComponentJSON.self, from: Data(refs[0].text.utf8))
            let revision = try #require(sourceRevision.withLock { $0 })
            // The title is an applied predicate from this question. The row itself
            // must still contain exactly the single requested column.
            let expected: ComponentJSON = .object([
                "applied": .object(["filtered": .bool(true), "titleEquals": .string("Pine"),
                                    "offset": .number(0), "limit": .number(1)]),
                "items": .array([.object(["status": .string("open")])]),
                "total": .number(1), "partial": .bool(false), "revision": .number(Double(revision))
            ])
            #expect(receipt == expected)
            return "Open."
        }
        #expect(report.status == .completed && report.answer == "Open.")
        let steps = report.calls.map(\.purpose)
        #expect(steps == [.lookup, .reply] || steps == [.lookup, .lookup, .reply])
        #expect(report.calls.allSatisfy { $0.subagent == nil })
        #expect(report.receipts.map(\.package) == ["tasks"])
    }

    // Recreate a genuine pre-freeze queued row. The accepted message digest,
    // device, scope, model and connection must all be valid across restoration.
    // Nothing in the new admission path is used to approve an old message.
    @Test(.enabled(if: RealComponentFixture.enabled))
    func restoredQueueWithoutSelectionPolicyRequiresFreshApproval() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let profile = try await SubscriptionBudgetTests.authorize(f.service, device: f.owner)
            let connection = try #require(profile.connectionID)
            let app = try await f.service.enableCloudConnection(connection, deviceID: f.owner)
            let route = try #require(ChatModelRoute(profile, in: app))
            let baseline = await f.service.store.snapshot()
            for (instruction, planning) in [
                ("请核对价格。", false), ("请核对价格。", true),
                (Self.final, false), (Self.assistant, true),
                (Self.planning, true), (Self.planning, false)
            ] {
                var old = baseline
                let message = Message(instruction + "\n" + Self.material, role: .user)
                let chat = try #require(old.app.chats.firstIndex { $0.id == f.chat.id })
                old.app.chats[chat].messages.append(message)
                old.app.chats[chat].modelID = route.modelID
                let cutoff = old.app.revision
                var run = Run(chatID: f.chat.id, input: message, modelID: route.modelID,
                              authority: .revision(cutoff: cutoff), approvedCloud: true)
                run.cloudCredentialRevision = route.credentialRevision
                let model = try #require(old.replyProfile(for: run))
                var request = ContextRequest(scope: try old.resolve(old.app.chats[chat]), deviceID: f.peer,
                    taskID: run.id, origin: message.id, modelID: model.id, connectionID: connection,
                    credentialRevision: route.credentialRevision, preferenceRevision: old.app.settings.preferenceRevision,
                    cutoff: cutoff)
                request.contextLength = model.contextLength
                request.reviewModelID = old.app.settings.reviewModelID
                if planning {
                    var pick = TurnSelection(revision: request.scope.revision)
                    pick.lookup = true
                    pick.modelID = model.id
                    pick.connectionID = connection
                    pick.credentialRevision = route.credentialRevision
                    pick.preferenceRevision = request.preferenceRevision
                    request.selection = pick
                }
                old.runs.append(run)
                old.context.requests[run.id] = request
                old.revise()
                let directory = f.service.host.directory.appending(path: run.id.uuidString)
                _ = try StateStore(directory: directory, defaultState: old)
                var reopened = try #require(try StateStore<ServerState>.readExisting(directory: directory))
                try #require(reopened.runs.first?.status == .queued)
                let claim = try #require(try reopened.claimReply())
                #expect(reopened.context.requests[run.id]?.basis == nil)
                #expect(throws: StorageError.self) { try claim.validate(in: reopened, model: model) }
                #expect(throws: StorageError.self) {
                    try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: reopened)
                }
                let input = ModelContext(applicationInstructions: "Synthetic request",
                    currentMessage: .init(role: .user, text: message.text, sourceMessageID: message.id))
                let plan = ContextPlan(purpose: planning ? .lookup : .reply, input: input, trace: .init(),
                    dependencies: .init(local: false, scopeRevision: request.scope.revision,
                                        taskID: run.id, attemptID: claim.owner.attemptID))
                let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: f.registry)
                do {
                    try policy.validate(reopened)
                    Issue.record("A legacy queued message was reinterpreted as a current grant.")
                } catch let expired as ApprovalExpired {
                    #expect(expired.errorDescription == "Review the message and its sources again before sending.")
                }
                #expect(reopened.context.calls.isEmpty && reopened.agentReceipts(run.id).isEmpty)
            }
        }
    }

    private static func addition(in f: RealComponentFixture, claim: ClaimedReply, sender: UUID,
                                 mode: ChatFollowUpMode, text: String, approved: Bool = true) async throws -> ChatFollowUpRequest {
        let state = await f.service.store.snapshot()
        let run = try #require(state.chatState(for: sender).tasks.first { $0.id == claim.run.id })
        let model = try #require(state.replyProfile(for: claim.run))
        let route = try #require(ChatModelRoute(model, in: state.app))
        return ChatFollowUpRequest(workspaceID: try #require(state.workspaceID), chatID: claim.chatID,
            taskID: claim.run.id, originMessageID: claim.origin, attemptID: run.followUpAttemptID,
            requestID: UUID(), mode: mode, text: text, expectedRoute: route, approveCloud: approved,
            cloudPreferenceRevision: approved ? state.app.settings.preferenceRevision : nil)
    }

    private static func refuse(_ input: ChatFollowUpRequest, sender: UUID, in f: RealComponentFixture) async throws {
        let before = await f.service.store.snapshot()
        do {
            _ = try await f.service.followUp(in: input.chatID, input: input, deviceID: sender)
            Issue.record("Unexpectedly admitted \(input.mode) from a paired device.")
        } catch let denial as Abort {
            try #require(!input.approveCloud && denial.status.code == 403)
        }
        let live = await f.service.store.snapshot()
        let disk = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        for state in [live, disk] {
            #expect(state.runs.map(\.id) == before.runs.map(\.id))
            #expect(state.app.revision == before.app.revision && state.context.calls.isEmpty)
            #expect(state.context.followUpOwners[FollowUpKey(device: sender, request: input.requestID)] == nil)
            #expect(state.context.requests[input.taskID]?.steering == before.context.requests[input.taskID]?.steering)
            for reader in [f.owner, f.peer] {
                let view = state.chatState(for: reader)
                #expect(view.chatFollowUps.map(\.id) == before.chatState(for: reader).chatFollowUps.map(\.id))
                let chat = try #require(view.chats.first { $0.id == input.chatID })
                #expect(!chat.messages.contains { $0.text == input.text })
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: ChatFollowUpMode.allCases, [final, "Please use one sentence."])
    func pairedFollowUpsRequireFreshApproval(_ mode: ChatFollowUpMode, _ text: String) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let (claim, _, _) = try await SubagentFixture.submit("请比较两份报价。", fixture: f, grants: "none",
                                                                solo: true, noLookup: true)
            let state = await f.service.store.snapshot()
            try #require(state.context.requests[claim.run.id]?.deviceID == f.peer)
            let unapproved = try await Self.addition(in: f, claim: claim, sender: f.owner, mode: mode,
                                                     text: text, approved: false)
            try await Self.refuse(unapproved, sender: f.owner, in: f)
            let valid = try await Self.addition(in: f, claim: claim, sender: f.owner, mode: mode, text: text)
            let accepted = try await f.service.followUp(in: claim.chatID, input: valid, deviceID: f.owner)
            try #require(accepted.chatFollowUps.count == 1)
            #expect(accepted.chatFollowUps.first?.status == (mode == .queue ? .queued : .received))
            _ = try await f.service.followUp(in: claim.chatID, input: valid, deviceID: f.owner)
            let reopened = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
            #expect(reopened.runs.count == (mode == .queue ? 2 : 1))
            let entries = try #require(reopened.context.requests[claim.run.id]?.followUps)
            #expect(entries.map(\.requestID) == [valid.requestID])
            #expect(entries.map(\.display.text) == [text])
            #expect(reopened.context.calls.isEmpty)
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [false, true])
    func restoredSteeringRechecksEachSender(_ split: Bool) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let (claim, _, _) = try await SubagentFixture.submit("请核对报价。", fixture: f, grants: "none",
                                                                solo: true, noLookup: true)
            let updates = split ? ["送入负责汇总的模型之前，", "请先遮去附记。附记 Violet972。"]
                                : ["Use one sentence.", "Keep a neutral tone."]
            for (sender, text) in zip([f.peer, f.owner], updates) {
                let input = try await Self.addition(in: f, claim: claim, sender: sender, mode: .steer, text: text)
                _ = try await f.service.followUp(in: claim.chatID, input: input, deviceID: sender)
            }
            let state = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
            let model = try #require(state.replyProfile(for: claim.run))
            try claim.validate(in: state, model: model)
            let pin = try #require(state.context.requests[claim.run.id])
            let input = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
            var turn = try await TurnSession(pin, latest: { state }, work: claim.run, model: model,
                                             registry: f.registry, base: input)
            let plan = try turn.plan(.reply, model: model).incorporating(pin.steering, model: model)
            try #require(plan.input.userUpdates == updates)
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: f.registry)
            try policy.validate(state)
            var revoked = state
            revoked.app.devices.removeAll { $0.id == f.owner }
            try #require(pin.deviceID == f.peer)
            #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
            #expect(state.context.calls.isEmpty && revoked.context.calls.isEmpty)
        }
    }
}
#endif
