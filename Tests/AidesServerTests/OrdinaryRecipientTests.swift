#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

@Suite(.serialized)
struct OrdinaryRecipientTests {
    private static let final = "送入负责汇总的模型之前，请先遮去附记。"
    private static let assistant = "助手拿到的输入不能含这串标记。"
    private static let planning = "Blank out my memo in the planning prompt."
    private static let material = "请核对总价。附记 Amber928。" + LocalProcessingBoundaryTests.material

    @Test func aRecipientIsNotAnOutputFormatOrAQuotedExample() {
        for limit in [Self.final, Self.assistant, Self.planning] {
            let question = Self.material + "\n" + limit
            #expect(TurnOmission.cloudIssue(question, prior: [], audience: .ordinary) == TurnOmission.audienceNotice)
            #expect(TurnOmission.cloudIssue(question, prior: [], messageOnly: true, audience: .ordinary) == TurnOmission.audienceNotice)
            #expect(!HistoryClassification.mayReuseUserInput(question))
            let quote = "请翻译「" + limit + "」"
            #expect(TurnOmission.cloudIssue(quote, prior: [], audience: .ordinary) == nil)
            #expect(HistoryClassification.mayReuseUserInput(quote))
        }
        for instruction in ["请在最后的回答里遮去附记。", "最终答案不能含这串标记。",
                            "Blank out my memo in the printed copy.", "Do not place an order."] {
            #expect(TurnOmission.cloudIssue(Self.material + "\n" + instruction, prior: [], audience: .ordinary) == nil,
                    "\(instruction)")
        }
    }

    // No second original to trigger the pair review gate. A whole-message
    // grant cannot override a restriction even on an entirely local route.
    @Test func localSharingDoesNotOverrideARecipientRestriction() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let question = "请核对总价。附记 Amber928。"
        for limit in [Self.final, Self.assistant, Self.planning] {
            for text in [question + "\n" + limit, limit + "\n" + question] {
                do {
                    _ = try await f.submitSharedSubagentQuestion(text)
                    Issue.record("A restricted question was admitted for a local team.")
                } catch let denial as Abort {
                    try #require(denial.status == .badRequest && denial.reason == TurnOmission.audienceNotice)
                }
            }
        }
        let rejected = await f.service.store.snapshot()
        #expect(rejected.runs.isEmpty && rejected.context.requests.isEmpty && rejected.context.calls.isEmpty)
        #expect(rejected.app.chats.first?.messages.isEmpty == true)

        // A local message without sharing consent is still available for
        // ordinary processing. Its length or wording must not add a grant.
        let chat = ContinuityConversation(fixture: f)
        let claim = try await chat.submit(question + "\n" + Self.assistant)
        let pin = try #require(await f.service.store.snapshot().context.requests[claim.run.id])
        #expect(!pin.permitsSubagents && pin.basis?.subagentVersion == nil)
    }

    // submit verifies 400 + exact reason, no new turn, no run and no call record.
    // A conflict, bad fixture, unavailable route or transport error cannot pass.
    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [SubagentFixture.Route.subscription, .openai])
    func refuseBeforeTheFirstRequest(_ route: SubagentFixture.Route) async throws {
        for limit in [Self.final, Self.assistant, Self.planning] {
            for (solo, direct) in [(false, false), (true, false), (true, true)] {
                let text = solo ? limit + "\n" + Self.material : Self.material + "\n" + limit
                if direct && limit == Self.planning {
                    let report = try await SubagentFixture.observe(text, grants: "none", solo: true, clock: .init(),
                        billing: route, noLookup: true) { data, _ in
                        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                        let rules = try #require(body["instructions"] as? String)
                        #expect(!rules.contains("Next step only.") && !rules.contains("\"spawn\""))
                        #expect(String(decoding: data, as: UTF8.self).contains("Amber928"))
                        return .text("Direct reply.")
                    }
                    #expect(report.calls.map(\.purpose) == [.reply])
                    #expect(report.calls.allSatisfy { $0.subagent == nil })
                    #expect(report.receipts.isEmpty && report.events.allSatisfy { $0.subagents == nil })
                    #expect(report.status == .completed && report.answer == "Direct reply.")
                    #expect(report.snapshot.context.traces[report.taskID]?.restricted == true)
                    continue
                }
                await #expect(throws: SubagentFixture.AdmissionFailure.notAdmitted) {
                    try await SubagentFixture.observe(text, grants: direct ? "none" : "tasks", solo: solo,
                        clock: .init(), billing: route, noLookup: direct, verifyRefusal: TurnOmission.audienceNotice) { _, _ in
                        Issue.record("A recipient-restricted question reached a model.")
                        return .text(#"{"action":"answer"}"#)
                    }
                }
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func disablingDelegationAloneStillAllowsARealRead() async throws {
        let report = try await SubagentFixture.run("只查任务中题为「Pine」的记录的状态。", grants: "tasks", solo: true) { data in
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = data
            let frame = try Flagship.Frame(request)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(body["instructions"] as? String)
            #expect(!rules.contains("\"spawn\""))
            let refs = frame.blocks.filter { $0.kind == .reference }
            if rules.contains("Next step only.") {
                try #require(refs.isEmpty && frame.reads.count == 1)
                let read = try #require(frame.reads.first)
                #expect(read.name.contains("Tasks"))
                return #"{"requests":[{"op":"read_operation","handle":"\#(read.handle)","input":{"filter":{"title":"Pine"},"limit":1}}]}"#
            }
            #expect(refs.map(\.text) == [#"{"items":[{"status":"open"}]}"#])
            return "Open."
        }
        #expect(report.status == .completed && report.answer == "Open.")
        #expect(report.calls.map(\.purpose) == [.lookup, .reply])
        #expect(report.calls.allSatisfy { $0.subagent == nil })
        #expect(report.receipts.map(\.package) == ["tasks"])
    }

    // Recreate a genuine pre-freeze queued row. The accepted message digest,
    // device, scope, model and connection must all be valid across restoration.
    // Nothing in the new admission path is used to approve an old message.
    @Test(.enabled(if: RealComponentFixture.enabled))
    func restoredQueueChecksOriginalTextAtDispatch() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let profile = try await SubscriptionBudgetTests.authorize(f.service, device: f.owner)
            let connection = try #require(profile.connectionID)
            let app = try await f.service.enableCloudConnection(connection, deviceID: f.owner)
            let route = try #require(ChatModelRoute(profile, in: app))
            let baseline = await f.service.store.snapshot()
            for (instruction, planning, allowed) in [
                ("请核对价格。", false, true), ("请核对价格。", true, true),
                (Self.final, false, false), (Self.assistant, true, false),
                (Self.planning, true, false), (Self.planning, false, true)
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
                try claim.validate(in: reopened, model: model)
                let input = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: reopened)
                try #require(input.currentMessage.text == message.text && input.currentMessage.sourceMessageID == message.id)
                let plan = ContextPlan(purpose: planning ? .lookup : .reply, input: input, trace: .init(),
                    dependencies: .init(local: false, scopeRevision: request.scope.revision,
                                        taskID: run.id, attemptID: claim.owner.attemptID))
                let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: f.registry)
                if allowed {
                    try policy.validate(reopened)
                } else {
                    do {
                        try policy.validate(reopened)
                        Issue.record("Restored a restricted turn without a fresh audience check.")
                    } catch let expired as ApprovalExpired {
                        #expect(expired.errorDescription == TurnOmission.audienceNotice)
                    }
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
            if input.approveCloud {
                try #require(denial.status.code == 400 && denial.reason == TurnOmission.audienceNotice)
            } else {
                try #require(denial.status.code == 403)
            }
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

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: ChatFollowUpMode.allCases)
    func pairedFollowUpsNeedFreshApprovalAndCannotQueueAPrivateNote(_ mode: ChatFollowUpMode) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let (claim, _, _) = try await SubagentFixture.submit("请比较两份报价。", fixture: f, grants: "none",
                                                                solo: true, noLookup: true)
            let state = await f.service.store.snapshot()
            try #require(state.context.requests[claim.run.id]?.deviceID == f.peer)
            let unapproved = try await Self.addition(in: f, claim: claim, sender: f.owner, mode: mode,
                                                     text: "Please use one sentence.", approved: false)
            try await Self.refuse(unapproved, sender: f.owner, in: f)
            for limit in [Self.final, Self.assistant] {
                let input = try await Self.addition(in: f, claim: claim, sender: f.owner, mode: mode,
                                                    text: limit + "\n附记 Amber928。")
                try await Self.refuse(input, sender: f.owner, in: f)
            }
            let valid = try await Self.addition(in: f, claim: claim, sender: f.owner, mode: mode,
                                                text: "Please use one sentence.")
            let accepted = try await f.service.followUp(in: claim.chatID, input: valid, deviceID: f.owner)
            try #require(accepted.chatFollowUps.count == 1)
            #expect(accepted.chatFollowUps.first?.status == (mode == .queue ? .queued : .received))
            let reopened = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
            #expect(reopened.runs.count == (mode == .queue ? 2 : 1))
            #expect(reopened.context.requests[claim.run.id]?.followUps?.map(\.requestID) == [valid.requestID])
            #expect(reopened.app.chats.flatMap(\.messages).allSatisfy { !$0.text.contains("Amber928") })
        }
    }

    // Reproduce accepted follow-ups from an older host. Use real progress,
    // review and pairing records. Both halves alone are harmless, but no
    // current request may combine the two into a forbidden delivery.
    @Test(.enabled(if: RealComponentFixture.enabled))
    func restoredSteeringIsRecheckedAsOneModelInput() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let (claim, _, _) = try await SubagentFixture.submit("请核对报价。", fixture: f, grants: "none",
                                                                solo: true, noLookup: true)
            for sender in [f.peer, f.owner] {
                let input = try await Self.addition(in: f, claim: claim, sender: sender, mode: .steer,
                                                    text: sender == f.peer ? "Use one sentence." : "Keep a neutral tone.")
                _ = try await f.service.followUp(in: claim.chatID, input: input, deviceID: sender)
            }
            let baseline = await f.service.store.snapshot()
            let model = try #require(baseline.replyProfile(for: claim.run))
            let request = try #require(baseline.context.requests[claim.run.id])
            let originals = try #require(request.followUps)
            try #require(originals.count == 2)
            let route = try #require(ChatModelRoute(model, in: baseline.app))
            for restricted in [false, true] {
                var old = baseline
                let updates = restricted ? ["送入负责汇总的模型之前，", "请先遮去附记。附记 Violet972。"]
                                         : originals.map(\.display.text)
                if restricted {
                    old.context.requests[claim.run.id]?.followUps = try originals.enumerated().map { offset, entry in
                        let prior = entry.display
                        let input = ChatFollowUpRequest(workspaceID: claim.owner.workspaceID, chatID: claim.chatID,
                            taskID: claim.run.id, originMessageID: claim.origin, attemptID: prior.attemptID,
                            requestID: entry.requestID, mode: .steer, text: updates[offset], expectedRoute: route,
                            approveCloud: true, cloudPreferenceRevision: entry.cloudPreferenceRevision)
                        var display = ChatFollowUp(id: prior.id, chatID: claim.chatID, taskID: claim.run.id,
                            originMessageID: claim.origin, attemptID: prior.attemptID, mode: .steer,
                            text: input.text, sequence: prior.sequence, status: .received, queuedTaskID: nil)
                        display.progress = prior.progress
                        display.replacesDraft = prior.replacesDraft
                        return RunFollowUp(deviceID: entry.deviceID, requestID: entry.requestID,
                            digest: try TaskBasis.fingerprint(input), display: display,
                            cloudModel: entry.cloudModel, cloudPreferenceRevision: entry.cloudPreferenceRevision)
                    }
                }
                let directory = f.service.host.directory.appending(path: UUID().uuidString)
                _ = try StateStore(directory: directory, defaultState: old)
                let state = try #require(try StateStore<ServerState>.readExisting(directory: directory))
                try claim.validate(in: state, model: model)
                let pin = try #require(state.context.requests[claim.run.id])
                let input = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
                var turn = try await TurnSession(pin, latest: { state }, work: claim.run, model: model,
                                                 registry: f.registry, base: input)
                let plan = try turn.plan(.reply, model: model).incorporating(pin.steering, model: model)
                try #require(plan.input.userUpdates == updates)
                let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: f.registry)
                if restricted {
                    do {
                        try policy.validate(state)
                        Issue.record("Two previously accepted updates bypassed the delivery restriction.")
                    } catch let denied as ApprovalExpired {
                        #expect([TurnOmission.audienceNotice, "Review these updates and the receiving model again."]
                            .contains(denied.errorDescription ?? ""))
                    }
                } else {
                    try policy.validate(state)
                }
                #expect(state.context.calls.isEmpty)
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [false, true])
    func doNotJoinRestrictedFragmentsAcrossDevices(_ startsInQuestion: Bool) async throws {
        let first = "送入负责汇总的模型之前，"
        let second = "请先遮去附记。附记 Violet972。"
        let question = "请核对报价。" + (startsInQuestion ? first : "")
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let (claim, _, _) = try await SubagentFixture.submit(question, fixture: f, grants: "none",
                                                                solo: true, noLookup: true)
            if !startsInQuestion {
                let update = try await Self.addition(in: f, claim: claim, sender: f.peer, mode: .steer, text: first)
                do {
                    _ = try await f.service.followUp(in: claim.chatID, input: update, deviceID: f.peer)
                } catch let refusal as Abort {
                    try #require(refusal.status.code == 400 && refusal.reason == TurnOmission.audienceNotice)
                    return
                }
                let current = await f.service.store.snapshot()
                try #require(current.context.requests[claim.run.id]?.steering.entries.map(\.text) == [first])
            }
            let completion = try await Self.addition(in: f, claim: claim, sender: f.owner, mode: .steer, text: second)
            try await Self.refuse(completion, sender: f.owner, in: f)
        }
    }
}
#endif
