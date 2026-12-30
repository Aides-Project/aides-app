#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

/// All admissions and attempt transitions use a temporary host. No provider,
/// tool, or child is started. Missing markers and both pre-default-tool
/// policies may describe a saved reply, never a fresh authorization.
struct SelectionPolicyUpgradeTests {
    enum Mode: CaseIterable, Sendable { case local, cloud, tools, team }

    private struct Fixture {
        let host: AidesServer.Host
        let service: AidesService
        let owner: UUID
        let model: ModelProfile
        let task: UUID
        let text = "Compare the two synthetic estimates."

        init(_ root: URL, mode: Mode) async throws {
            let host = try AidesServer.Host(environment: [
                "AIDES_DATA_DIR": root.appending(path: "data").path,
                "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path
            ], deviceDescription: .init(family: .mini))
            let service = try await AidesService(host: host)
            let owner = try await service.pair(code: host.createInvite(), name: "Synthetic").deviceID
            let paired = await service.store.snapshot()
            let workspace = try #require(paired.workspaceID)
            if mode == .tools {
                var registration = DeviceCall(.register, workspace: workspace)
                registration.profile = .init(owner, alias: "Fixture", enabled: false, description: host.deviceDescription)
                registration.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
                _ = try await service.deviceCall(registration, device: owner)
            }
            let connection = CloudConnection(method: .chatGPTSubscription, isEnabled: true, credentialRevision: 7)
            let model = mode == .local
                ? ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
                : ModelProfile(name: "Cloud", kind: .chatGPT, endpoint: "", model: "synthetic",
                               hasCredential: true, connectionID: connection.id)
            let chat = Chat(title: "Synthetic", role: .task)
            try await service.store.update { state in
                state.app.chats = [chat]
                state.app.models = [model]
                if !model.kind.isLocal { state.app.cloudConnections = [connection] }
                state.revise()
            }
            let state = await service.store.snapshot()
            let route = try #require(ChatModelRoute(model, in: state.app))
            var choice = TurnSelection(revision: state.contextRevision ?? 0)
            choice.modelID = route.modelID
            choice.connectionID = route.connectionID
            choice.credentialRevision = route.credentialRevision
            if mode == .tools {
                let offer = try #require(state.agentToolOffer(for: owner))
                choice.agentTools = AgentToolGrant(offer: offer, web: true, terminal: true, terminalVersion: 2)
            } else if mode == .team {
                choice.preferenceRevision = state.app.settings.preferenceRevision
                choice.lookup = true
                choice.subagents = true
                choice.sharedSubagentInput = SharedSubagentInput(text)
            }
            var input = NewMessage(text: text, modelID: model.id, approveCloud: !model.kind.isLocal,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil,
                selection: mode == .tools || mode == .team ? choice : nil, expectedRoute: route, requestID: UUID())
            if mode == .tools {
                input.agentToolProof = try host.createDesktopProof(workspace: workspace, device: owner)
            }
            try #require(state.chatState(for: owner).inputPolicyVersion == AppState.currentInputPolicy)
            var previous = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
            try #require(input.inputPolicyVersion == 3)
            for version in [nil, 1, 2] as [Int?] {
                previous.removeValue(forKey: "inputPolicyVersion")
                if let version { previous["inputPolicyVersion"] = version }
                let oldBytes = try JSONSerialization.data(withJSONObject: previous)
                let oldRequest = try JSONDecoder().decode(NewMessage.self, from: oldBytes)
                try #require(oldRequest.inputPolicyVersion == version)
                await #expect(throws: Abort.self) {
                    _ = try await service.message(in: chat.id, input: oldRequest, deviceID: owner,
                                                  agentToolRoute: mode == .tools, terminalVersion: choice.agentTools?.terminalVersion)
                }
            }
            if mode == .tools {
                let current = try #require(choice.agentTools?.offer)
                var offered = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
                for retired in [1, 2] {
                    offered["version"] = retired
                    let previous = try JSONDecoder().decode(AgentToolOffer.self, from: JSONSerialization.data(withJSONObject: offered))
                    var reused = input
                    reused.selection?.agentTools = AgentToolGrant(offer: previous, web: true, terminal: true, terminalVersion: 2)
                    await #expect(throws: Abort.self) {
                        _ = try await service.message(in: chat.id, input: reused, deviceID: owner,
                                                      agentToolRoute: true, terminalVersion: 2)
                    }
                }
            }
            let before = await service.store.snapshot()
            try #require(before.runs.isEmpty && before.context.calls.isEmpty)
            // All failures must precede consumption of the one-shot local proof.
            _ = try await service.message(in: chat.id, input: input, deviceID: owner, agentToolRoute: mode == .tools,
                                          terminalVersion: choice.agentTools?.terminalVersion)
            let queued = await service.store.snapshot()
            let run = try #require(queued.runs.first(where: { $0.chatID == chat.id }))
            try #require(run.status == .queued)
            try queued.validateRequest(run, model: model)
            let pin = try #require(queued.context.requests[run.id])
            try #require(pin.basis?.selectionPolicy == AppState.currentInputPolicy)
            if mode == .tools { try #require(pin.selection?.agentTools == choice.agentTools) }
            if mode == .team { try #require(pin.permitsSubagents) }
            self.host = host
            self.service = service
            self.owner = owner
            self.model = model
            task = run.id
        }

        func writePreviousFormat(policyVersion: Int? = nil) async throws {
            let task = self.task
            try await service.store.update { state in
                let current = try #require(state.context.requests[task])
                let data = try AppJSON.encoder().encode(current)
                var fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                var basis = try #require(fields["basis"] as? [String: Any])
                let policy = basis.removeValue(forKey: "selectionPolicy") as? Int
                try #require(policy == AppState.currentInputPolicy)
                if let policyVersion { basis["selectionPolicy"] = policyVersion }
                fields["basis"] = basis
                let bytes = try JSONSerialization.data(withJSONObject: fields)
                let previous = try AppJSON.decoder().decode(ContextRequest.self, from: bytes)
                try #require(previous.basis?.selectionPolicy == policyVersion)
                #expect(previous.basis?.defaultTools == false)
                try previous.validateFormat()
                var roundTrip = previous
                roundTrip.basis?.selectionPolicy = policy
                try #require(try TaskBasis.fingerprint(roundTrip) == TaskBasis.fingerprint(current))
                state.context.requests[task] = previous
                state.revise()
            }
        }

        func readBack(policyVersion: Int? = nil) throws -> ServerState {
            let saved = try #require(try StateStore<ServerState>.readExisting(directory: host.directory))
            let pin = try #require(saved.context.requests[task])
            let work = try #require(saved.runs.first(where: { $0.id == task }))
            let chat = try #require(saved.app.chats.first(where: { $0.id == work.chatID }))
            try #require(pin.basis != nil && pin.basis?.selectionPolicy == policyVersion)
            let accepted = try work.acceptedInput(in: chat, request: pin)
            #expect(accepted.message.text == text)
            return saved
        }
    }

    @Test(arguments: Mode.allCases, [nil, 1, 2] as [Int?])
    func queuedGrantCannotDispatchUnderNewPolicy(_ mode: Mode, policyVersion: Int?) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root, mode: mode)
        let fresh = await f.service.store.snapshot()
        let approved = try #require(fresh.context.requests[f.task]?.basis)
        try await f.writePreviousFormat(policyVersion: policyVersion)
        var saved = try f.readBack(policyVersion: policyVersion)
        #expect(saved.runs.first?.status == .queued)
        var recovered = saved
        recovered.recoverChatQueue()
        if mode == .tools {
            #expect(recovered.runs.first?.status == .failed)
            #expect(recovered.context.calls.isEmpty)
        }

        // Also exercise the worker that already has the job. No startup
        // cleanup or attempt mismatch can account for this dispatch veto.
        let pending = try saved.claimReply()
        let claim = try #require(pending)
        let old = try #require(saved.context.requests[f.task])
        try claim.run.checkAuthority(old)
        if mode == .tools {
            #expect(old.selection?.agentTools?.web == true)
            #expect(old.selection?.agentTools?.terminal == true)
        }
        if mode == .team { #expect(old.selection?.subagents == true) }
        var control = saved
        control.context.requests[f.task]?.basis = approved
        let pin = try #require(control.context.requests[f.task])
        try claim.validate(in: control, model: f.model)
        let registry = ComponentRegistry(workspace: f.host.directory)
        let plan: ContextPlan
        if mode == .tools {
            let input = ModelContext(applicationInstructions: "Fixture", preference: nil, history: [],
                currentMessage: .init(role: .user, text: f.text, sourceMessageID: pin.origin))
            var trace = ContextTrace()
            trace.approved = true
            trace.restricted = true
            trace.calls = 1
            let dependencies = PlanDependencies(local: false, scopeRevision: pin.scope.revision,
                taskID: pin.taskID, attemptID: pin.attemptID)
            plan = ContextPlan(purpose: .reply, input: input, trace: trace, dependencies: dependencies)
        } else {
            let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: control)
            var session = try await TurnSession(pin, latest: fixedState(control), work: claim.run, model: f.model,
                                                registry: registry, base: base)
            plan = try session.plan(.reply, model: f.model)
        }
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry,
                                    agentToolStep: mode == .tools ? 0 : nil)
        try policy.validate(control)
        #expect(throws: StorageError.self) {
            try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: saved)
        }
        #expect(throws: ApprovalExpired.self) { try policy.validate(saved) }
        #expect(saved.context.calls.isEmpty)
        #expect(try f.readBack(policyVersion: policyVersion).context.calls.isEmpty)
    }

    @Test(arguments: [Mode.local, .cloud], [nil, 1, 2, AppState.currentInputPolicy] as [Int?])
    func interruptedRetryNeedsCurrentPolicy(_ mode: Mode, policyVersion: Int?) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root, mode: mode)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        try await f.service.store.update { state in
            try state.stopReply(claim, status: .waiting, reason: "interrupted")
        }
        if policyVersion != AppState.currentInputPolicy {
            try await f.writePreviousFormat(policyVersion: policyVersion)
            #expect(try f.readBack(policyVersion: policyVersion).runs.first?.status == .waiting)
            do {
                _ = try await f.service.resumeTask(f.task, deviceID: f.owner)
                Issue.record("Previous policy was retried")
            } catch let error as Abort {
                #expect(error.status == .conflict)
            }
            let old = try f.readBack(policyVersion: policyVersion)
            #expect(old.runs.first?.status == .waiting)
            #expect(old.context.requests[f.task]?.attemptID == claim.owner.attemptID)
            #expect(old.context.calls.isEmpty)
        } else {
            _ = try await f.service.resumeTask(f.task, deviceID: f.owner)
            let current = await f.service.store.snapshot()
            #expect(current.runs.first?.status == .queued)
            #expect(current.context.calls.isEmpty)
        }
    }

    @Test(arguments: [Mode.local, .cloud], [nil, 1, 2] as [Int?])
    func completedReplyAndReceiptRemainReadable(_ mode: Mode, policyVersion: Int?) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root, mode: mode)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let call = UUID()
        let model = f.model
        try await f.service.store.update { state in
            let result = CallResult(id: call, output: .init(text: "Saved answer", inputTokens: nil, outputTokens: nil))
            try state.reserveCall(call, for: claim, purpose: .reply, modelID: model.id)
            state.context.calls[call]?.dispatchedAt = .now
            var trace = ContextTrace()
            trace.approved = !model.kind.isLocal
            trace.calls = 1
            try state.completeReply(claim, model: model, result: result, trace: trace, history: [])
        }
        try await f.writePreviousFormat(policyVersion: policyVersion)
        var old = try f.readBack(policyVersion: policyVersion)
        old.recoverChatQueue()
        let displayed = old.chatState(for: f.owner)
        #expect(displayed.chats.first?.messages.map(\.text) == [f.text, "Saved answer"])
        #expect(old.runs.first?.status == .completed)
        #expect(old.context.calls.count == 1)
        #expect(old.context.calls[call]?.receivedAt != nil)
        let pending = try old.claimReply()
        #expect(pending == nil)
    }
}
#endif
