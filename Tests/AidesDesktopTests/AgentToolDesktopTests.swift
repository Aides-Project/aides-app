#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Share the serialized URLProtocol fixture with the other delivery tests.
/// Both proof generation and HTTP stay inside the process.
extension MessageLocationTests {
    @MainActor private final class Proofs {
        var calls: [[String]] = []
        var value = String(repeating: "d", count: 64)
        var beforeReply: (() -> Void)?
    }

    private func withToolHost(_ kind: ProviderKind = .openAI, local: Bool = true, loopback: Bool = true,
                              check: @MainActor (Workspace, FollowWindowPeer, ChatTurnTarget,
                                                 ContextOptions, AgentToolOffer, Proofs) async throws -> Void) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        if kind == .mlx {
            peer.model = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
            peer.state.models = [peer.model]
        } else {
            let id = CloudPreviewData.save(kind == .chatGPT ? .chatGPTSubscription : .openAIKey, to: &peer.state)
            try #require(peer.state.enableCloudConnection(id) == true)
            peer.model = try #require(peer.state.chatModels.first(where: { $0.kind == kind }))
        }
        peer.state.chats[0].modelID = peer.model.id
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        let offer = AgentToolOffer(host: peer.device, account: NSUserName(), searchProvider: "Mwmbl",
                                   workspace: peer.cursor.workspaceID)
        var options = ContextOptions(revision: 42, items: [])
        options.agentTools = offer
        peer.contextOptions = options
        let proofs = Proofs()
        let isolated = WorkspaceConnectionStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let fixture = LocalPairingFixture(store: isolated, credential: nil) { command, arguments in
            guard command == "desktop-proof" else { throw ServerError.invalidResponse }
            proofs.calls.append(arguments)
            proofs.beforeReply?()
            return proofs.value
        }
        try await LocalPairingFixture.$current.withValue(fixture) {
            try await ServerClient.$testSession.withValue(peer.session) {
                let workspace = Workspace()
                workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
                defer { workspace.stopTestPeer() }
                let boot = SyncBootstrap(state: peer.state, cursor: peer.cursor, progress: [])
                if loopback {
                    let endpoint = try ServerEndpoint("https://127.0.0.1:51439")
                    let client = ServerClient(endpoint: endpoint, credential: .init(token: "synthetic", deviceID: peer.device))
                    try workspace.activateLoopbackPeer(boot, using: client, local: local)
                } else {
                    try workspace.activateTestPeer(boot, device: peer.device, local: local)
                }
                workspace.files.stop()
                let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
                workspace.chatRoutesSeen[peer.chat.id] = target.route
                try await check(workspace, peer, target, options, offer, proofs)
            }
        }
    }

    private func reviewed(_ text: String, in workspace: Workspace, peer: FollowWindowPeer, target: ChatTurnTarget,
                          options: ContextOptions) throws -> ChatSubmissionApproval {
        var approval = workspace.submissionApproval(for: peer.chat)
        let review = try #require(ChatAgentToolReview(original: text, approval: approval, target: target,
            workspace: workspace, options: options, attached: false))
        approval.agentTools = ChatAgentToolApproval(review)
        return approval
    }

    @Test(arguments: [ProviderKind.openAI, .chatGPT, .mlx], [1, 2, 3])
    func agentToolSingleTurn(_ kind: ProviderKind, flags: Int) async throws {
        try await withToolHost(kind) { workspace, peer, target, options, offer, proofs in
            let id = peer.chat.id
            var selection = target.initialSelection(options.revision)
            #expect(!selection.hasChoices && selection.agentTools == nil)
            selection.chooseAgentTools(offer, web: flags != 2, terminal: flags != 1)
            #expect(selection.hasChoices && target.accepts(selection, in: options))
            workspace.turnSelections[id] = selection
            let text = "Check the example."
            let missing = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: !kind.isLocal)
            #expect(!missing && proofs.calls.isEmpty && peer.initialPaths.isEmpty)

            let approval = try reviewed(text, in: workspace, peer: peer, target: target, options: options)
            let sent = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: !kind.isLocal, approval: approval)
            try #require(sent)
            #expect(peer.initialPaths == ["/api/v1/chats/" + id.uuidString + "/agent-tools-v1"])
            #expect(proofs.calls == [[offer.workspace.uuidString, offer.host.uuidString]])
            struct Body: Decodable {
                let text: String
                let expectedRoute: ChatModelRoute
                let approveCloud: Bool
                let selection: TurnSelection
                let agentToolProof: String
            }
            let data = try #require(peer.initialBodies.first)
            let body = try AppJSON.decoder().decode(Body.self, from: data)
            #expect(body.expectedRoute == target.route && body.text == text && body.approveCloud == !kind.isLocal)
            #expect(body.agentToolProof == proofs.value)
            #expect(body.selection.agentTools == AgentToolGrant(offer: offer, web: flags != 2, terminal: flags != 1))
            #expect(body.selection.permitsAgentTools)
            #expect(workspace.turnSelections[id] == nil && workspace.pendingSubmission(in: id) == nil)
            workspace.turnSelections[id] = selection
            let replay = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: !kind.isLocal, approval: approval)
            #expect(!replay && proofs.calls.count == 1 && peer.initialPaths.count == 1)

            var running = peer.task
            running.agentWeb = flags != 2
            running.agentTerminal = flags != 1
            running.followUpModes = []
            #expect(running.agentToolNotice != nil)
            await workspace.cancel(peer.task.id)
            #expect(peer.cancellations == [running.id])
        }
    }

    @Test func agentToolRequiresVerifiedLocalLease() async throws {
        for (local, loopback) in [(false, true), (true, false)] {
            try await withToolHost(local: local, loopback: loopback) { workspace, peer, target, options, offer, proofs in
                #expect(target.verifiedAgentTools(in: workspace, options: options) == nil)
                var selection = target.initialSelection(options.revision)
                selection.chooseAgentTools(offer, web: true, terminal: true)
                workspace.turnSelections[peer.chat.id] = selection
                let review = ChatAgentToolReview(original: "Example", approval: workspace.submissionApproval(for: peer.chat),
                    target: target, workspace: workspace, options: options, attached: false)
                #expect(review == nil && proofs.calls.isEmpty && peer.initialBodies.isEmpty)
            }
        }
    }

    @Test func agentToolConflictingSourcesNeverGrant() async throws {
        try await withToolHost { workspace, peer, target, options, offer, _ in
            for wrong in [
                AgentToolOffer(host: UUID(), account: offer.account, searchProvider: "Mwmbl", workspace: offer.workspace),
                AgentToolOffer(host: offer.host, account: offer.account + "-other", searchProvider: "Mwmbl", workspace: offer.workspace),
                AgentToolOffer(host: offer.host, account: offer.account, searchProvider: "Mwmbl", workspace: UUID())
            ] {
                #expect(!target.verifiesAgentToolOffer(wrong, in: workspace))
            }
            let edits: [(inout TurnSelection) -> Void] = [
                { $0.lookup = true }, { $0.subagents = true }, { $0.approvePreference = true },
                { $0.approved = [UUID()] }, { $0.documents = [UUID()] }, { $0.messageOnly = true },
                { $0.selectedOnly = true }, { $0.skill = UUID() }, { $0.reference = UUID() }
            ]
            for edit in edits {
                var selection = target.initialSelection(options.revision)
                edit(&selection)
                selection.chooseAgentTools(offer, web: true, terminal: true)
                #expect(selection.agentTools == nil)
                selection.agentTools = .init(offer: offer, web: true, terminal: true)
                #expect(!target.accepts(selection, in: options))
            }
            var selection = target.initialSelection(options.revision)
            selection.chooseAgentTools(offer, web: true, terminal: false)
            workspace.turnSelections[peer.chat.id] = selection
            let attached = ChatAgentToolReview(original: "Example", approval: workspace.submissionApproval(for: peer.chat),
                target: target, workspace: workspace, options: options, attached: true)
            #expect(attached == nil)
            #expect(selection.excludesProjectCheck)
            #expect(workspace.selectedMaterialIssue(selection, in: peer.chat.id, attached: true) != nil)
            #expect(workspace.selectedMaterialIssue(selection, in: peer.chat.id, attached: false) == nil)
            selection.chooseAgentTools(offer, web: false, terminal: false)
            #expect(selection.agentTools == nil && !selection.hasChoices)
        }
    }

    enum ToolChange: CaseIterable { case text, choice, route, chatModel, revision, unsupported, malformedProof, revokeDuringProof }
    @Test(arguments: ToolChange.allCases)
    func agentToolRevalidatesBeforeSubmission(_ change: ToolChange) async throws {
        try await withToolHost { workspace, peer, target, options, offer, proofs in
            let id = peer.chat.id
            var selection = target.initialSelection(options.revision)
            selection.chooseAgentTools(offer, web: false, terminal: true)
            workspace.turnSelections[id] = selection
            let approval = try reviewed("Example", in: workspace, peer: peer, target: target, options: options)
            var message = "Example"
            switch change {
            case .text: message += " changed"
            case .choice: workspace.turnSelections[id]?.agentTools?.web = true
            case .route: workspace.chatRoutesSeen[id] = nil
            case .chatModel: workspace.state.chats[0].modelID = UUID()
            case .revision:
                var newer = ContextOptions(revision: options.revision + 1, items: [])
                newer.agentTools = offer
                peer.contextOptions = newer
            case .unsupported: peer.contextOptions?.agentTools = nil
            case .malformedProof: proofs.value = String(repeating: "x", count: 64)
            case .revokeDuringProof: proofs.beforeReply = { workspace.clearSources(in: id) }
            }
            let sent = await workspace.send(message, in: id, modelID: peer.model.id, approveCloud: true, approval: approval)
            #expect(!sent && peer.initialBodies.isEmpty && workspace.pendingSubmission(in: id) == nil)
            let expected = change == .malformedProof || change == .revokeDuringProof ? 1 : 0
            #expect(proofs.calls.count == expected)
        }
    }

    @Test(arguments: [true, false])
    func agentToolNoFallbackOrAutomaticRetry(_ missing: Bool) async throws {
        try await withToolHost { workspace, peer, target, options, offer, proofs in
            var choice = target.initialSelection(options.revision)
            choice.chooseAgentTools(offer, web: true, terminal: true)
            let id = peer.chat.id
            workspace.turnSelections[id] = choice
            peer.missingAgentToolsRoute = missing
            peer.loseAcknowledgement = !missing
            let approval = try reviewed("Example", in: workspace, peer: peer, target: target, options: options)
            let sent = await workspace.send("Example", in: id, modelID: peer.model.id, approveCloud: true, approval: approval)
            #expect(sent == !missing)
            #expect(peer.initialPaths == ["/api/v1/chats/" + id.uuidString + "/agent-tools-v1"])
            #expect(proofs.calls.count == 1)
            if missing {
                #expect(workspace.turnSelections[id]?.agentTools == choice.agentTools)
                #expect(workspace.error == ChatAgentToolReview.unsupported)
            }
        }
    }
}
#endif
