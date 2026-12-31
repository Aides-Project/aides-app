import AidesCore
import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Admission and receipt tests use only transient state. No account, provider
/// or worker is contacted. The runtime tests cover the actual worker handoff.
struct ContinuingTeamGrantTests {
    private static let text = "Translate ‘只在本机’ and compare the two dates."

    private struct Fixture {
        var state: ServerState
        let model: ModelProfile
        let claim: ClaimedReply
        let pin: ContextRequest

        init(_ kind: ProviderKind, continuing: Bool = true, review: Bool = false,
             tokenLimit: Int? = nil) throws {
            var state = ServerState()
            state.workspaceID = UUID()
            state.contextRevision = 3
            let sender = PairedDevice(name: "Synthetic sender")
            state.app.devices = [PairedDevice(name: "Host"), sender]
            let method: CloudConnectionMethod = kind == .chatGPT ? .chatGPTSubscription : .openAIKey
            let connection = CloudConnection(method: method, isEnabled: true, credentialRevision: 7)
            state.app.cloudConnections = kind.isLocal ? [] : [connection]
            let target = ModelProfile(name: "Selected", kind: kind,
                endpoint: kind.isLocal ? "" : method.endpoint, model: "synthetic",
                hasCredential: !kind.isLocal, connectionID: kind.isLocal ? nil : connection.id,
                downloadAvailable: kind.isLocal, contextLength: 32_768)
            let other = ModelProfile(name: "Other", kind: .mlx, endpoint: "", model: "second",
                                     downloadAvailable: true)
            state.app.models = [target, other]
            state.app.settings.defaultModelID = other.id
            if review { state.app.settings.reviewModelID = other.id }
            var chat = Chat(title: "Test", role: .task)
            let text = ContinuingTeamGrantTests.text
            let message = Message(text, role: .user)
            chat.messages.append(message)
            state.app.chats = [chat]
            let scope = try state.resolve(chat)
            let route = try #require(ChatModelRoute(target, in: state.app))
            var choice = TurnSelection(revision: scope.revision)
            choice.modelID = route.modelID
            choice.connectionID = route.connectionID
            choice.credentialRevision = route.credentialRevision
            choice.preferenceRevision = state.app.settings.preferenceRevision
            choice.executionTokenLimit = tokenLimit
            choice.lookup = true
            choice.subagents = true
            choice.sharedSubagentInput = SharedSubagentInput(text, continuing: continuing)
            let input = NewMessage(text: text, modelID: target.id, approveCloud: !kind.isLocal,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice,
                expectedRoute: route, requestID: UUID())
            let task = UUID()
            try state.enqueueMessage(message, input: input, replyID: task, deviceID: sender.id,
                scope: scope, model: target, hostInfo: .init(family: .mini))
            let active = try #require(try state.claimReply())
            try active.validate(in: state, model: target)
            self.state = state
            model = target
            claim = active
            pin = try #require(state.context.requests[task])
        }

        /// Simulates only the accounting boundary. A receipt may be filled
        /// exactly once, including for a late result that costs tokens.
        @discardableResult
        mutating func charge(_ job: SubagentDispatch? = nil, review: Bool = false) throws -> UUID {
            let id = UUID()
            let recipient = try #require(review ? claim.reviewModelID : model.id)
            try state.reserveCall(id, for: claim, purpose: review ? .review : .lookup,
                                  modelID: recipient, reviewing: review ? .lookup : nil, subagent: job)
            state.context.calls[id]?.dispatchedAt = .now
            let received = state.receiveUsage(id, for: claim.owner, inputTokens: 17, outputTokens: 3, networkBytes: 0)
            try #require(received)
            let repeatReceipt = state.receiveUsage(id, for: claim.owner, inputTokens: 17,
                                                    outputTokens: 3, networkBytes: 0)
            #expect(!repeatReceipt)
            return id
        }
    }

    @Test func changingATicketVersionDoesNotChangeTheReviewedScope() throws {
        for continuing in [true, false] {
            let ticket = SharedSubagentInput(Self.text, continuing: continuing)
            let bytes = try AppJSON.encoder().encode(ticket)
            let restored = try AppJSON.decoder().decode(SharedSubagentInput.self, from: bytes)
            #expect(restored.continuing == continuing && restored.matches(Self.text))
            #expect(!restored.matches(Self.text + " "))
            var fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            fields["version"] = continuing ? 1 : 2
            let changed = try AppJSON.decoder().decode(SharedSubagentInput.self,
                from: JSONSerialization.data(withJSONObject: fields))
            #expect(!changed.matches(Self.text))
        }
    }

    @Test(arguments: [ProviderKind.mlx, .openAI, .chatGPT])
    func oldApprovalIsNotAContinuingGrant(_ kind: ProviderKind) throws {
        for continuing in [false, true] {
            let f = try Fixture(kind, continuing: continuing)
            let pin = try AppJSON.decoder().decode(ContextRequest.self, from: AppJSON.encoder().encode(f.pin))
            try pin.validateFormat()
            try pin.checkTeamInput(Self.text, local: kind.isLocal)
            #expect(pin.basisVersion == (continuing ? 14 : 11))
            #expect(pin.permitsSubagents && pin.hasReviewedTeamInput)
            #expect(pin.continuingTeam == continuing)
            #expect(pin.requiresFreshTeamReview != continuing)
            #expect(pin.permitsContinuedPlanning == continuing)
            #expect(pin.basis?.defaultTools == false && pin.ordinaryHostOffer == nil)
            #expect(throws: (any Error).self) { try pin.checkTeamInput(Self.text + "!", local: kind.isLocal) }
            var changed = pin
            changed.basisVersion = continuing ? 11 : 14
            #expect(!changed.permitsSubagents)
            #expect(throws: StorageError.self) { try changed.validateFormat() }
            changed = pin
            changed.basis?.selectionPolicy = 3
            #expect(!changed.permitsSubagents && !changed.continuingTeam)
            if continuing {
                #expect(throws: StorageError.self) { try changed.validateFormat() }
            } else {
                try changed.validateFormat() // The prior ticket remains readable.
            }
        }
    }

    @Test(arguments: [ProviderKind.mlx, .openAI, .chatGPT])
    func neitherDefaultModelNorAnotherDeviceCanTakeOverTheGrant(_ kind: ProviderKind) throws {
        let f = try Fixture(kind)
        let other = f.state.app.models[1]
        #expect(f.state.app.settings.defaultModelID == other.id && f.pin.modelID == f.model.id)
        #expect(throws: StorageError.self) { try f.claim.validate(in: f.state, model: other) }
        var changed = f.state
        changed.app.models[0] = ModelProfile(id: f.model.id, name: f.model.name, kind: kind,
            endpoint: f.model.endpoint, model: "replacement", hasCredential: f.model.hasCredential,
            connectionID: f.model.connectionID, downloadAvailable: kind.isLocal, contextLength: 32_768)
        #expect(throws: StorageError.self) { try f.claim.validate(in: changed, model: f.model) }
        changed = f.state
        changed.app.devices.removeAll { $0.id == f.pin.deviceID }
        #expect(throws: (any Error).self) { try f.claim.validate(in: changed, model: f.model) }
        if !kind.isLocal {
            changed = f.state
            changed.app.cloudConnections?[0].credentialRevision = 8
            #expect(throws: StorageError.self) { try f.claim.validate(in: changed, model: f.model) }
        }
        var stale = f.pin
        stale.selection?.modelID = other.id
        #expect(!stale.permitsSubagents)
        #expect(throws: StorageError.self) { try stale.validateFormat() }
        stale = f.pin
        stale.needsNewApproval = true
        try stale.validateFormat()
        #expect(!stale.permitsSubagents)
        #expect(throws: StorageError.self) { try stale.checkTeamInput(Self.text, local: kind.isLocal) }
        #expect(f.state.context.calls.isEmpty && changed.context.calls.isEmpty)
    }

    @Test func continuingSlotsAreBoundToAnExactReviewAndChargedOnce() throws {
        var f = try Fixture(.openAI, review: true)
        let digest = String(repeating: "a", count: 64)
        let child = UUID()
        let first = SubagentDispatch(id: child, round: 1, digest: digest)
        #expect(throws: ObsoleteAttempt.self) { try f.charge(first, review: true) }
        try f.charge(review: true)
        let parent = try f.charge()
        #expect(f.state.context.teamCharge == nil)
        #expect(throws: ObsoleteAttempt.self) { try f.charge(first) }
        let reviewed = try f.charge(first, review: true)
        #expect(f.state.context.teamCharge == reviewed)
        let replacement = SubagentDispatch(id: child, round: 1, digest: String(repeating: "b", count: 64))
        #expect(throws: StorageError.self) { try f.charge(replacement) }
        let received = try f.charge(first)
        #expect(f.state.context.teamCharge == received)
        #expect(throws: StorageError.self) { try f.charge(first) }
        for round in 2...8 {
            let job = SubagentDispatch(id: child, round: round, digest: digest)
            try f.charge(job, review: true)
            try f.charge(job)
        }
        try f.state.validateSubagentCalls()
        #expect(f.state.subagentCalls(f.pin.taskID) == 8 && f.state.consumedLookups(for: f.pin.taskID) == 1)
        #expect(f.state.app.metrics.requests == 18)
        #expect(f.state.app.metrics.inputTokens == 306 && f.state.app.metrics.outputTokens == 54)
        var lostPlan = f.state
        lostPlan.context.calls[parent]?.receivedAt = nil
        #expect(throws: StorageError.self) { try lostPlan.validateSubagentCalls() }
        f.state.context.calls[reviewed] = nil
        #expect(throws: StorageError.self) { try f.state.validateSubagentCalls() }
    }

    @Test func continuingUsesTheApprovedWindowButCannotOverrunIt() throws {
        let f = try Fixture(.openAI)
        let frame = ModelContext(applicationInstructions: String(repeating: "x", count: 34_000),
                                 currentMessage: .init(role: .user, text: Self.text))
        #expect(try !SubagentDispatch.fits(frame, model: f.model))
        #expect(try SubagentDispatch.fits(frame, model: f.model, continuing: f.pin.continuingTeam))
        var smaller = f.model
        smaller.contextLength = 16_384
        #expect(try !SubagentDispatch.fits(frame, model: smaller, continuing: f.pin.continuingTeam))
    }

    @Test func oldTaskKeepsEveryOriginalLimit() throws {
        let workers = (1...4).map { _ in UUID() }
        let digest = String(repeating: "a", count: 64)
        func job(_ id: UUID?, _ round: Int) -> SubagentDispatch {
            .init(id: id, round: round, digest: digest)
        }
        for continuing in [false, true] {
            var f = try Fixture(.mlx, continuing: continuing)
            try f.charge()
            for id in workers.prefix(3) { try f.charge(job(id, 1)) }
            if continuing {
                try f.charge(job(workers[3], 1))
                try f.charge(job(workers[0], 2))
                try f.charge(job(workers[0], 3))
                try f.charge(job(nil, 4))
                #expect(f.state.subagentCalls(f.pin.taskID) == 7)
            } else {
                #expect(throws: StorageError.self) { try f.charge(job(workers[3], 1)) }
                #expect(throws: StorageError.self) { try f.charge(job(workers[0], 3)) }
                #expect(throws: StorageError.self) { try f.charge(job(nil, 4)) }
                for id in workers.prefix(3) { try f.charge(job(id, 2)) }
                #expect(throws: StorageError.self) { try f.charge(job(nil, 1)) }
                #expect(f.state.subagentCalls(f.pin.taskID) == 6)
            }
            try f.state.validateSubagentCalls()
        }
    }

    @Test func onlyAContinuingGrantCanPinATeamBudget() throws {
        #expect(throws: (any Error).self) { try Fixture(.openAI, continuing: false, tokenLimit: 32_768) }
        #expect(throws: (any Error).self) { try Fixture(.openAI, tokenLimit: 0) }
        let f = try Fixture(.openAI, tokenLimit: 32_768)
        let bytes = try AppJSON.encoder().encode(f.pin)
        var recovered = try AppJSON.decoder().decode(ContextRequest.self, from: bytes)
        try recovered.validateFormat()
        #expect(recovered.selection?.executionTokenLimit == 32_768 && recovered.permitsSubagents)
        for changed in [Int?.none, 65_536] {
            recovered.selection?.executionTokenLimit = changed
            #expect(throws: StorageError.self) { try recovered.validateFormat() }
        }
    }

    @Test func incompleteWorkerChargeDoesNotFundAnotherWorker() throws {
        // Once the planner has spent 20 tokens, the first worker may start.
        // While its charge is unknown, a second worker would eat into the
        // protected 32,768-token answer window by exactly one token.
        var f = try Fixture(.openAI, tokenLimit: 98_323)
        try f.charge()
        let id = UUID()
        let first = SubagentDispatch(id: UUID(), round: 1, digest: String(repeating: "a", count: 64))
        let second = SubagentDispatch(id: UUID(), round: 1, digest: String(repeating: "b", count: 64))
        try f.state.reserveCall(id, for: f.claim, purpose: .lookup, modelID: f.model.id, subagent: first)
        f.state.context.calls[id]?.dispatchedAt = .now
        #expect(f.state.context.calls[id]?.executionTokenReservation == 32_768)
        for received in [false, true] {
            var view = f
            if received {
                let accepted = view.state.receiveUsage(id, for: view.claim.owner, inputTokens: 1,
                                                        outputTokens: nil, networkBytes: 0)
                try #require(accepted)
            }
            try view.state.validateSubagentCalls()
            let usage = try view.state.executionTokenUsage(for: f.pin.taskID, modelID: f.model.id, purpose: .lookup)
            #expect(usage.pendingCalls == 1 && usage.pendingTokens == 32_768)
            #expect(usage.remaining == 65_535 && usage.window == 32_768)
            #expect(throws: ExecutionBudgetExceeded.self) { try view.charge(second) }
            #expect(view.state.context.calls.count == 2)
        }
        let complete = f.state.receiveUsage(id, for: f.claim.owner, inputTokens: 17,
                                            outputTokens: 3, networkBytes: 0)
        try #require(complete)
        try f.charge(second)
        try f.state.validateSubagentCalls()
        #expect(f.state.context.calls.count == 3)
    }

    @Test func twoWorkersCannotBothSpendTheFinalReviewAllowance() throws {
        let targetWindow = 32_768
        let reviewWindow = 65_536
        let pair = targetWindow + reviewWindow
        // Settle the planner and its reviewer for 20 tokens each, leaving
        // precisely one reviewed worker and one reviewed answer.
        var f = try Fixture(.openAI, review: true, tokenLimit: 40 + 2 * pair)
        try f.charge(review: true)
        try f.charge()
        let first = SubagentDispatch(id: UUID(), round: 1, digest: String(repeating: "a", count: 64))
        let second = SubagentDispatch(id: UUID(), round: 1, digest: String(repeating: "b", count: 64))
        let reviewer = try #require(f.claim.reviewModelID)
        let review = UUID()
        try f.state.reserveCall(review, for: f.claim, purpose: .review, modelID: reviewer,
                                reviewing: .lookup, subagent: first)
        f.state.context.calls[review]?.dispatchedAt = .now
        #expect(f.state.context.calls[review]?.executionTokenReservation == reviewWindow)
        #expect(throws: ExecutionBudgetExceeded.self) { try f.charge(second, review: true) }
        #expect(f.state.context.calls.count == 3 && f.state.context.teamCharge == review)
        // Settle the entire reviewer window. Charging it again when the
        // reviewed lookup starts would incorrectly block that lookup.
        let received = f.state.receiveUsage(review, for: f.claim.owner, inputTokens: reviewWindow - 4,
                                             outputTokens: 4, networkBytes: 0)
        try #require(received)
        let lookup = UUID()
        try f.state.reserveCall(lookup, for: f.claim, purpose: .lookup, modelID: f.model.id, subagent: first)
        f.state.context.calls[lookup]?.dispatchedAt = .now
        let usage = try f.state.executionTokenUsage(for: f.pin.taskID, modelID: f.model.id, purpose: .reply)
        #expect(usage.remaining == pair && usage.pendingTokens == targetWindow)
        #expect(throws: ExecutionBudgetExceeded.self) { try f.charge(second, review: true) }
        #expect(f.state.context.calls.count == 4 && f.state.context.teamCharge == lookup)
        try f.state.validateSubagentCalls()
    }
}
