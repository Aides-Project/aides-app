import AidesCore
import AidesExecution
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

/// In-memory admission only. No provider, account, host storage or model.
private struct GrantFixture {
    var state = ServerState()
    let device = PairedDevice(name: "Synthetic")
    let model: ModelProfile

    init(cloud: Bool) {
        if cloud {
            let connection = CloudConnection(method: .chatGPTSubscription, isEnabled: true, credentialRevision: 7)
            state.app.cloudConnections = [connection]
            model = ModelProfile(name: "Fixture", kind: .chatGPT, endpoint: "", model: "synthetic",
                                 hasCredential: true, connectionID: connection.id)
        } else {
            model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "local", downloadAvailable: true)
        }
        state.workspaceID = UUID()
        state.contextRevision = 0
        state.app.devices = [device]
        state.app.models = [model]
        state.app.chats = [Chat(title: "Fixture", role: .task)]
    }

    func selection() -> TurnSelection {
        var choice = TurnSelection(revision: 0)
        choice.modelID = model.id
        choice.connectionID = model.connectionID
        choice.credentialRevision = state.app.cloudConnection(for: model)?.credentialRevision
        choice.preferenceRevision = state.app.settings.preferenceRevision
        choice.lookup = true
        choice.subagents = true
        return choice
    }

    mutating func admit(_ choice: TurnSelection? = nil, text: String = "Compare the milestones.",
                        route: Bool = true, target: UUID? = nil) throws -> ContextRequest {
        var choice = choice
        if choice?.subagents == true { choice?.sharedSubagentInput = SharedSubagentInput(text) }
        let message = Message(text, role: .user)
        let run = UUID()
        let input = NewMessage(text: text, modelID: model.id, approveCloud: !model.kind.isLocal,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice, targetDevice: target,
            expectedRoute: route ? ChatModelRoute(model, in: state.app) : nil, requestID: UUID())
        state.app.chats[0].messages.append(message)
        let scope = try state.resolve(state.app.chats[0])
        try state.enqueueMessage(message, input: input, replyID: run, deviceID: device.id,
                                 scope: scope, model: model, hostInfo: .init(family: .mini))
        let pin = try #require(state.context.requests[run])
        try pin.validateFormat()
        return pin
    }
}

struct SubagentGrantTests {
    @Test func localOrdinaryTurnsOnlyAndNoImplicitUpgradeOnRestore() throws {
        var f = GrantFixture(cloud: false)
        let fresh = try f.admit()
        #expect(fresh.deviceTurn != nil)
        #expect(!fresh.permitsSubagents)
        #expect(fresh.basisVersion == 1)
        var prior = fresh
        prior.basis?.subagentVersion = nil
        let old = try AppJSON.decoder().decode(ContextRequest.self, from: AppJSON.encoder().encode(prior))
        try old.validateFormat()
        #expect(!old.permitsSubagents)
        let sensitive = try f.admit(text: "Summarize a medical record.")
        #expect(!sensitive.permitsSubagents)
        let targeted = try f.admit(target: f.device.id)
        #expect(!targeted.permitsSubagents)
        var limited = f.selection()
        limited.lookup = false
        limited.subagents = nil
        limited.messageOnly = true
        let isolated = try f.admit(limited)
        #expect(!isolated.permitsSubagents)
        let narrow = try f.admit(text: "Use only this message. Translate the previous paragraph about “Copper Path”.")
        #expect(!narrow.permitsSubagents)
    }

    @Test func cloudLookupConsentIsSeparateAndExplicitPermissionExpiresWithTurn() throws {
        var f = GrantFixture(cloud: true)
        let choice = f.selection()
        let pinned = try f.admit(choice)
        #expect(pinned.basisVersion == 11)
        #expect(pinned.basis?.subagentVersion == 1)
        #expect(pinned.permitsSubagents)
        let restored = try AppJSON.decoder().decode(ContextRequest.self, from: AppJSON.encoder().encode(pinned))
        try restored.validateFormat()
        #expect(restored.permitsSubagents)
        var lookupOnly = choice
        lookupOnly.subagents = nil
        let next = try f.admit(lookupOnly)
        #expect(!next.permitsSubagents)
        #expect(next.basis?.subagentVersion == nil)
        let plain = try f.admit()
        #expect(!plain.permitsSubagents)
        var revoked = restored
        revoked.needsNewApproval = true
        try revoked.validateFormat()
        #expect(!revoked.permitsSubagents)
    }

    @Test func cloudGrantCannotSurviveRecipientOrConsentChanges() throws {
        var f = GrantFixture(cloud: true)
        let pin = try f.admit(f.selection())
        let run = try #require(f.state.runs.first)
        try f.state.validateRequest(run, model: f.model)
        f.state.app.cloudConnections?[0].credentialRevision = 8
        #expect(throws: StorageError.self) { try f.state.validateRequest(run, model: f.model) }
        for variation in 0...5 {
            var altered = pin
            switch variation {
            case 0: altered.basis?.subagentVersion = nil
            case 1: altered.basis?.subagentVersion = 2
            case 2: altered.selection?.subagents = nil
            case 3: altered.selection?.lookup = false
            case 4: altered.selection?.connectionID = UUID()
            default: altered.basisVersion = 1
            }
            #expect(!altered.permitsSubagents)
            #expect(throws: StorageError.self) { try altered.validateFormat() }
        }
    }

    @Test func dedicatedModesAndStaleOrMissingCloudReviewsAreRejected() {
        for variation in 0...9 {
            var f = GrantFixture(cloud: true)
            var choice = f.selection()
            switch variation {
            case 0: choice.lookup = false
            case 1: choice.selectedOnly = true
            case 2: choice.messageOnly = true
            case 3: choice.record = UUID()
            case 4: choice.analysisDocuments = [UUID(), UUID()]
            case 5: choice.workspaceSources = []
            case 6: choice.credentialRevision = 6
            case 7: choice.handoffChatID = UUID()
            case 8: choice.preferenceRevision = nil
            default: break
            }
            #expect(throws: (any Error).self) { _ = try f.admit(choice, route: variation != 9) }
        }
    }

    @Test func oldHostAndSelectionCarryNoAdditionalCapability() throws {
        let legacy = Data(#"{"revision":1,"items":[]}"#.utf8)
        let options = try AppJSON.decoder().decode(ContextOptions.self, from: legacy)
        #expect(options.subagentVersion == nil)
        let oldChoice = Data(#"{"revision":1,"lookup":true,"approved":[],"documents":[]}"#.utf8)
        let choice = try AppJSON.decoder().decode(TurnSelection.self, from: oldChoice)
        #expect(choice.subagents == nil)
        let wire = String(decoding: try AppJSON.encoder().encode(choice), as: UTF8.self)
        #expect(!wire.contains("subagents"))
    }
}

extension SubagentGrantTests {
    @Test func neitherBrokenNorCompleteMarkersCanFallBackToWholeApproval() throws {
        for cloud in [false, true] {
            let fixture = GrantFixture(cloud: cloud)
            for text in ["I1: one", "I2: two", "I1: one\nI1: two", "I1: one\nI2: two",
                         "I1: one\nI2: two\nI3: three", "Check both.\nI1: one\nI2:"] {
                var consent = fixture.selection()
                consent.sharedSubagentInput = SharedSubagentInput(text)
                do {
                    try SharedSubagentGrant.validate(consent, message: text, local: !cloud)
                    Issue.record("A marked or incomplete pair became a shared question.")
                } catch let denial as Abort {
                    #expect(denial.status == .conflict && denial.reason == SharedSubagentGrant.pairNotice)
                }
            }
        }
    }

    @Test func onlyCurrentExplicitReviewAllowsSharingOnBothRoutes() throws {
        for cloud in [false, true] {
            var fixture = GrantFixture(cloud: cloud)
            let team = fixture.selection()
            for text in [
                "报价有两条。送入负责汇总的模型之前，请先遮去附记。",
                "助手拿到的输入不能含这串标记。", "Blank out my memo in the planning prompt."
            ] {
                var fresh = fixture
                let pin = try fresh.admit(team, text: text)
                #expect(pin.permitsSubagents)
                var revoked = pin
                revoked.needsNewApproval = true
                #expect(!revoked.permitsSubagents)
                #expect(throws: (any Error).self) { try pin.checkTeamInput(text + "!", local: !cloud) }
                #expect(fresh.state.context.calls.isEmpty)
            }
            let shared = try fixture.admit(team, text: "One checker only checks price and the other checks delivery.")
            #expect(shared.permitsSubagents)
        }
        // Local-only is a destination decision, not a refusal of local checks.
        var local = GrantFixture(cloud: false)
        let allowed = try local.admit(local.selection(), text: "仅限本机处理。请分头核对价格与日期。")
        #expect(allowed.permitsSubagents)
        var direct = local.selection()
        direct.lookup = false
        direct.subagents = nil
        direct.messageOnly = true
        let plain = try local.admit(direct, text: "Blank out my memo in the planning prompt.")
        #expect(!plain.permitsSubagents)
    }
}

// Only the queued snapshot is persisted. The pending amendment is injected
// into the claimed attempt to test the dispatch gate separately from admission.
extension SubagentGrantTests {
    @Test func reopenedLocalTeamRechecksOriginalAndPendingAmendment() throws {
        enum Case: CaseIterable { case oldTeam, missingVersion, disabled, restrictedUpdate, ordinaryUpdate }
        let restricted = "Blank out my memo in the planning prompt."
        for example in Case.allCases {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = GrantFixture(cloud: false)
            let model = fixture.model
            var old = fixture.state
            let updating = example == .restrictedUpdate || example == .ordinaryUpdate
            let message = Message(updating ? "Compare the milestones." : restricted, role: .user)
            old.app.chats[0].messages.append(message)
            old.app.chats[0].modelID = model.id
            let scope = try old.resolve(old.app.chats[0])
            let run = Run(chatID: scope.chatID, input: message, modelID: model.id,
                          authority: .frozen(cutoff: old.app.revision))
            var pin = ContextRequest(scope: scope, deviceID: fixture.device.id, taskID: run.id,
                origin: message.id, modelID: model.id, connectionID: nil, credentialRevision: nil,
                preferenceRevision: old.app.settings.preferenceRevision, cutoff: old.app.revision)
            pin.contextLength = model.contextLength
            if updating {
                var choice = fixture.selection()
                choice.sharedSubagentInput = SharedSubagentInput(message.text)
                pin.selection = choice
            }
            if example == .disabled {
                var choice = fixture.selection()
                choice.lookup = false
                choice.subagents = false
                pin.selection = choice
            }
            old.runs.append(run)
            try pin.freeze(work: run, model: model, in: old)
            if example == .oldTeam { pin.basis?.subagentVersion = SubagentGrant.version }
            if example == .missingVersion { pin.basis?.subagentVersion = nil }
            try #require(pin.basis != nil)
            try pin.validateFormat()
            old.context.requests[run.id] = pin
            old.revise()
            _ = try StateStore(directory: root, defaultState: old)
            var state = try #require(try StateStore<ServerState>.readExisting(directory: root))
            try #require(state.runs.first?.status == .queued)
            let claim = try #require(try state.claimReply())
            try claim.validate(in: state, model: model)
            let marked = updating
            try #require(state.context.requests[run.id]?.permitsSubagents == marked)
            if updating {
                let text = example == .restrictedUpdate ? restricted : "Use one sentence."
                let request = ChatFollowUpRequest(workspaceID: claim.owner.workspaceID, chatID: claim.chatID,
                    taskID: run.id, originMessageID: claim.origin, attemptID: claim.owner.attemptID,
                    requestID: UUID(), mode: .steer, text: text,
                    expectedRoute: try #require(ChatModelRoute(model, in: state.app)),
                    approveCloud: false, cloudPreferenceRevision: nil)
                let display = ChatFollowUp(id: UUID(), chatID: claim.chatID, taskID: run.id, originMessageID: claim.origin,
                    attemptID: claim.owner.attemptID, mode: .steer, text: text, sequence: 1,
                    status: .received, queuedTaskID: nil)
                state.context.requests[run.id]?.followUps = [RunFollowUp(deviceID: fixture.device.id,
                    requestID: request.requestID, digest: try TaskBasis.fingerprint(request), display: display)]
                #expect(state.context.requests[run.id]?.permitsSubagents == false)
            }
            let restored = try #require(state.context.requests[run.id])
            let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
            let input = base.including([], localOnly: true, removalOrder: [])
            for purpose in [ContextPurpose.lookup, .reply] {
                let plan = try ContextPlan(purpose: purpose, input: input, trace: .init(),
                    dependencies: .init(local: true, scopeRevision: scope.revision, taskID: run.id,
                                        attemptID: claim.owner.attemptID)).incorporating(restored.steering, model: model)
                #expect(plan.input.userUpdates.count == (updating ? 1 : 0))
                var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: ComponentRegistry(workspace: root))
                try policy.validate(state)
                if purpose == .lookup {
                    policy.lookupDeadline = .now + .seconds(10)
                    policy.subagentSource = "message"
                    policy.subagent = .init(id: UUID(), round: 1, digest: String(repeating: "a", count: 64))
                    #expect(throws: ApprovalExpired.self) { try policy.validate(state) }
                }
            }
            #expect(state.context.calls.isEmpty && state.agentReceipts(run.id).isEmpty)
        }
    }
}
