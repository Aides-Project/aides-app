#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Share the serialized URLProtocol fixture with the other delivery tests.
/// Both proof generation and HTTP stay inside the process.
extension MessageLocationTests {
    @MainActor final class Proofs {
        var calls: [[String]] = []
    }

    func withToolHost(_ kind: ProviderKind = .openAI, local: Bool = true, loopback: Bool = true,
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
        peer.state.supportsLocalSolo = true
        peer.state.inputPolicyVersion = AppState.currentInputPolicy
        let viewer = try JSONDecoder().decode(PairedDevice.self, from: Data(
            #"{"id":"\#(peer.device.uuidString)","name":"Reviewer","createdAt":0}"#.utf8))
        let host = local ? viewer : PairedDevice(name: "Studio")
        peer.state.devices = local ? [viewer] : [viewer, host]
        let offer = AgentToolOffer(host: host.id, account: local ? NSUserName() : "remote-executor", searchProvider: "Mwmbl",
                                   workspace: peer.cursor.workspaceID)
        var options = ContextOptions(revision: 42, items: [])
        options.agentTools = offer
        options.agentTerminalVersion = 2
        options.chatBrowse = offer
        peer.contextOptions = options
        let proofs = Proofs()
        let isolated = WorkspaceConnectionStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let fixture = LocalPairingFixture(store: isolated, credential: nil) { command, arguments in
            guard command == "desktop-proof" else { throw ServerError.invalidResponse }
            proofs.calls.append(arguments)
            throw ServerError.invalidResponse
        }
        try await LocalPairingFixture.$current.withValue(fixture) {
            let workspace = Workspace()
            workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
            try await workspace.withTestTransport(peer.session) {
                let boot = SyncBootstrap(state: peer.state, cursor: peer.cursor, progress: [])
                if loopback {
                    let endpoint = try ServerEndpoint("https://127.0.0.1:51439")
                    let client = ServerClient(endpoint: endpoint, credential: .init(token: "synthetic", deviceID: peer.device))
                    try workspace.activateLoopbackPeer(boot, using: client, local: local)
                } else {
                    try workspace.activateTestPeer(boot, device: peer.device, local: local)
                }
                workspace.files.stop()
                workspace.files.board.host = host.id
                var executor = DeviceProfile(host.id, alias: "")
                executor.verifiedHost = true
                workspace.files.board.profiles = [executor]
                let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
                workspace.chatRoutesSeen[peer.chat.id] = target.route
                try await check(workspace, peer, target, options, offer, proofs)
            }
        }
    }

    private func savedOffer(_ offer: AgentToolOffer, version: Int) throws -> AgentToolOffer {
        let saved = try AppJSON.encoder().encode(offer)
        var fields = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        fields["version"] = version
        return try AppJSON.decoder().decode(AgentToolOffer.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    @Test func agentToolRejectsMisdirectedLocalLease() async throws {
        try await withToolHost(local: true, loopback: false) { workspace, peer, target, _, offer, proofs in
            #expect(!target.verifiesAgentToolOffer(offer, in: workspace))
            #expect(proofs.calls.isEmpty && peer.initialBodies.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func agentToolPairedLeaseFollowsTheVerifiedExecutionHost(loopback: Bool) async throws {
        try await withToolHost(.mlx, local: false, loopback: loopback) { workspace, peer, target, _, offer, proofs in
            try #require(offer.host != peer.device)
            #expect(target.verifiesAgentToolOffer(offer, in: workspace))
            for id in [offer.host, peer.device] {
                workspace.state.devices.removeAll { $0.id == id }
                #expect(!target.verifiesAgentToolOffer(offer, in: workspace))
                workspace.state = peer.state
            }
            workspace.files.board.host = peer.device
            #expect(!target.verifiesAgentToolOffer(offer, in: workspace))
            workspace.files.board.host = offer.host
            workspace.files.board.profiles[0].verifiedHost = false
            #expect(!target.verifiesAgentToolOffer(offer, in: workspace))
            workspace.files.board.profiles[0].verifiedHost = true
            #expect(target.verifiesAgentToolOffer(offer, in: workspace))
            workspace.files.board.profiles.append(DeviceProfile(offer.host, alias: "Duplicate"))
            #expect(!target.verifiesAgentToolOffer(offer, in: workspace))
            workspace.files.board.profiles.removeLast()
            workspace.stopTestPeer()
            #expect(!target.verifiesAgentToolOffer(offer, in: workspace))
            #expect(proofs.calls.isEmpty && peer.initialBodies.isEmpty)
        }
    }

    @Test(arguments: [ProviderKind.openAI, .chatGPT, .mlx])
    func agentToolIdentityAndRevocation(_ kind: ProviderKind) async throws {
        try await withToolHost(kind) { workspace, peer, target, _, offer, proofs in
            try #require(target.verifiesAgentToolOffer(offer, in: workspace))
            for wrong in [
                AgentToolOffer(host: UUID(), account: offer.account, searchProvider: "Mwmbl", workspace: offer.workspace),
                AgentToolOffer(host: offer.host, account: offer.account + "-other", searchProvider: "Mwmbl", workspace: offer.workspace),
                AgentToolOffer(host: offer.host, account: offer.account, searchProvider: "Mwmbl", workspace: UUID()),
                AgentToolOffer(host: offer.host, account: offer.account, searchProvider: "  ", workspace: offer.workspace)
            ] {
                #expect(!target.verifiesAgentToolOffer(wrong, in: workspace))
            }
            for version in [1, 2, 3, AgentToolOffer.currentVersion + 1] {
                let wrong = try savedOffer(offer, version: version)
                #expect(!target.verifiesAgentToolOffer(wrong, in: workspace))
            }
            for version: Int? in [nil, 1, 2, 3, AppState.currentInputPolicy + 1] {
                workspace.state.inputPolicyVersion = version
                #expect(!target.verifiesAgentToolOffer(offer, in: workspace))
            }
            workspace.state = peer.state
            if kind.isLocal {
                workspace.state.models = []
            } else {
                let i = try #require(workspace.state.cloudConnections?.firstIndex { $0.id == target.route.connectionID })
                let revision = try #require(target.route.credentialRevision)
                workspace.state.cloudConnections?[i].credentialRevision = revision + 1
                #expect(!target.verifiesAgentToolOffer(offer, in: workspace))
                workspace.state = peer.state
                workspace.state.cloudConnections?[i].isEnabled = false
            }
            #expect(!target.verifiesAgentToolOffer(offer, in: workspace))
            let sent = await workspace.send("Changed route", in: peer.chat.id, modelID: peer.model.id, approveCloud: !kind.isLocal)
            #expect(!sent && proofs.calls.isEmpty && peer.initialPaths.isEmpty)
            #expect(peer.contextRequests == 0 && workspace.pendingSubmission(in: peer.chat.id) == nil)
        }
    }

    enum RetiredGrant: CaseIterable { case web, terminal, combined, browse }

    // These are persisted inputs, not choices offered by the current composer.
    // Even a local, verified host advertising the same tools cannot revive them.
    @Test(arguments: [ProviderKind.openAI, .chatGPT, .mlx], RetiredGrant.allCases)
    func savedToolGrantNeverFallsBack(_ kind: ProviderKind, grant: RetiredGrant) async throws {
        try await withToolHost(kind) { workspace, peer, target, options, offer, proofs in
            let id = peer.chat.id
            var source = Chat(title: peer.chat.title, role: .task)
            source.messages = [Message("Old question", role: .user), Message("Old answer", role: .assistant)]
            peer.state.chats.append(source)
            workspace.state = peer.state
            let pair = try #require(ChatBrowseSelection(chat: source, firstUser: source.messages[0].id,
                                                       lastReply: source.messages[1].id, in: workspace.state))
            try #require(target.verifiesAgentToolOffer(offer, in: workspace))
            for version in [1, 2, 3, AgentToolOffer.currentVersion, AgentToolOffer.currentVersion + 1] {
                let old = try savedOffer(offer, version: version)
                var choice = target.initialSelection(options.revision)
                if grant == .browse {
                    choice.lookup = true
                    choice.chatBrowse = ChatBrowseGrant(offer: old, chats: [pair])
                } else {
                    choice.agentTools = AgentToolGrant(offer: old, web: grant != .terminal, terminal: grant != .web,
                                                       terminalVersion: version >= 2 && grant != .web ? 2 : nil)
                }
                let restored = try AppJSON.decoder().decode(TurnSelection.self, from: AppJSON.encoder().encode(choice))
                try #require(restored.stagesHostTools && ChatReviewBaseline(choice).matches(restored))
                #expect(!restored.compatibleWithMessageOnly && !restored.compatibleWithSelectedOnly)
                #expect(!target.accepts(restored, in: options))
                #expect(!WorkspaceLookup.available(restored, from: peer.chat.areaID, in: workspace.state))
                #expect(!workspace.acceptsInput(restored))
                workspace.turnSelections[id] = restored
                let sent = await workspace.send("Keep this draft", in: id, modelID: peer.model.id, approveCloud: !kind.isLocal,
                                                approval: workspace.submissionApproval(for: peer.chat))
                #expect(!sent && workspace.error == TurnSelection.retiredToolsNotice)
                #expect(ChatReviewBaseline(choice).matches(workspace.turnSelections[id]))
                #expect(workspace.pendingSubmission(in: id) == nil)
                #expect(peer.initialPaths.isEmpty && peer.initialBodies.isEmpty && peer.initialSubmissions.isEmpty)
                #expect(peer.contextRequests == 0 && peer.referencePreviews.isEmpty && proofs.calls.isEmpty)
                #expect(peer.attempts.isEmpty && peer.state.tasks.isEmpty && peer.chat.messages.isEmpty)
            }
        }
    }

    @Test func savedToolContractsDoNotExpandOrCombine() async throws {
        try await withToolHost { workspace, peer, target, options, offer, proofs in
            let legacy = AgentToolGrant(offer: try savedOffer(offer, version: 1), web: true, terminal: true)
            let old = try AppJSON.decoder().decode(AgentToolGrant.self, from: AppJSON.encoder().encode(legacy))
            #expect(old == legacy && old.terminalVersion == nil && old.maxSteps == 6)
            let v3 = AgentToolGrant(offer: try savedOffer(offer, version: 3), web: true, terminal: true, terminalVersion: 2)
            #expect(v3.maxSteps == 24)
            let newer = AgentToolGrant(offer: offer, web: true, terminal: true, terminalVersion: 2)
            #expect(newer.validToolVersion && newer.maxSteps == nil)
            for malformed in [AgentToolGrant(offer: offer, web: true, terminal: false, terminalVersion: 2),
                              AgentToolGrant(offer: offer, web: false, terminal: true, terminalVersion: 3)] {
                #expect(!malformed.validToolVersion)
                var choice = target.initialSelection(options.revision)
                choice.agentTools = malformed
                #expect(!choice.permitsAgentTools && !workspace.acceptsInput(choice))
            }
            let edits: [(inout TurnSelection) -> Void] = [
                { $0.lookup = true }, { $0.subagents = true }, { $0.approvePreference = true },
                { $0.approved = [UUID()] }, { $0.documents = [UUID()] }, { $0.messageOnly = true },
                { $0.selectedOnly = true }, { $0.skill = UUID() }, { $0.reference = UUID() }
            ]
            for edit in edits {
                var choice = target.initialSelection(options.revision)
                choice.agentTools = old
                edit(&choice)
                #expect(!choice.permitsAgentTools && !target.accepts(choice, in: options))
                #expect(!workspace.acceptsInput(choice))
            }
            workspace.state.inputPolicyVersion = nil
            var narrow = target.messageOnlySelection(options.revision)
            try #require(workspace.acceptsInput(narrow))
            narrow.agentTools = old
            #expect(!workspace.acceptsInput(narrow))
            #expect(proofs.calls.isEmpty && peer.initialBodies.isEmpty)
        }
    }

    @Test func restoredBrowseGrantKeepsExactBoundsAndRejectsChangedOriginals() throws {
        var chat = Chat(title: "Range", role: .task)
        chat.messages = [Message("One", role: .user), Message("A", role: .assistant),
                         Message("Two", role: .user), Message("B", role: .assistant),
                         Message("Three", role: .user), Message("C", role: .assistant)]
        var state = AppState()
        state.chats = [chat]
        let selected = try #require(ChatBrowseSelection(chat: chat, firstUser: chat.messages[2].id,
                                                       lastReply: chat.messages[3].id, in: state))
        let offer = AgentToolOffer(host: UUID(), account: "fixture", searchProvider: "fixture", workspace: UUID())
        let grant = ChatBrowseGrant(offer: try savedOffer(offer, version: 2), chats: [selected], reviewer: UUID())
        let restored = try AppJSON.decoder().decode(ChatBrowseGrant.self, from: AppJSON.encoder().encode(grant))
        try #require(restored == grant && restored.valid && restored.chats == [selected])
        #expect(selected.turns == 1 && selected.chat == chat.id)
        #expect(!ChatBrowseGrant(offer: offer, chats: [selected, selected]).valid)
        func snapshot(_ source: Chat) -> ChatBrowseSelection? {
            ChatBrowseSelection(chat: source, firstUser: selected.firstUser, lastReply: selected.lastReply, in: state)
        }
        chat.messages[1] = Message("Not selected", role: .assistant, id: chat.messages[1].id)
        #expect(snapshot(chat) == selected)
        for i in [2, 3] {
            var edited = chat
            edited.messages[i] = Message("Edited", role: chat.messages[i].role, id: chat.messages[i].id)
            #expect(snapshot(edited) != selected)
        }
        var renamed = Chat(title: "Changed", role: .task, id: chat.id)
        renamed.messages = chat.messages
        #expect(snapshot(renamed) != selected)
        chat.archivedAt = .now
        #expect(snapshot(chat) == nil)
    }

    @Test(arguments: RetiredGrant.allCases)
    func oldToolReceiptCanStillBeStopped(_ grant: RetiredGrant) async throws {
        try await withToolHost { workspace, peer, _, _, _, proofs in
            peer.beginNext("Previously accepted")
            try #require(peer.task.agentToolNotice == nil)
            if grant == .browse { peer.state.tasks[0].chatBrowse = true }
            if grant == .web || grant == .combined { peer.state.tasks[0].agentWeb = true }
            if grant == .terminal || grant == .combined { peer.state.tasks[0].agentTerminal = true }
            workspace.state = try AppJSON.decoder().decode(AppState.self, from: AppJSON.encoder().encode(peer.state))
            let old = try #require(workspace.state.tasks.first)
            #expect(old.agentToolNotice?.isEmpty == false && old.inputMessageID == peer.chat.messages.first?.id)
            await workspace.cancel(old.id)
            #expect(peer.cancellations == [old.id] && peer.task.status == .cancelled)
            #expect(peer.initialBodies.isEmpty && peer.attempts.isEmpty && proofs.calls.isEmpty)
        }
    }

    @Test(arguments: [ProviderKind.openAI, .chatGPT, .mlx],
          ["只在本机，别联网，别查聊天。", "Run a command, browse the web and read my files."])
    func defaultInputSendsNoLegacyGrant(_ kind: ProviderKind, text: String) async throws {
        for local in [true, false] {
            try await checkDefaultInput(kind, text: text, local: local)
        }
    }

    private func checkDefaultInput(_ kind: ProviderKind, text: String, local: Bool) async throws {
        try await withToolHost(kind, local: local) { workspace, peer, target, _, offer, proofs in
            let id = peer.chat.id
            try #require(target.verifiesAgentToolOffer(offer, in: workspace))
            try #require(workspace.turnSelections[id] == nil && workspace.acceptsInput(nil))
            peer.loseAcknowledgement = true
            let sent = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: !kind.isLocal)
            try #require(sent && !peer.loseAcknowledgement && peer.initialBodies.count == 1)
            struct Wire: Decodable {
                let text: String
                let expectedRoute: ChatModelRoute
                let requestID: UUID
                let inputPolicyVersion: Int
                let approveCloud: Bool
            }
            let data = peer.initialBodies[0]
            let wire = try AppJSON.decoder().decode(Wire.self, from: data)
            #expect(wire.text.utf8.elementsEqual(text.utf8) && wire.expectedRoute == target.route)
            #expect(wire.inputPolicyVersion == AppState.currentInputPolicy && wire.approveCloud == !kind.isLocal)
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(Set(fields.keys).isDisjoint(with: ["selection", "agentToolProof", "agentTools", "chatBrowse", "operation"]))
            #expect(peer.initialSubmissions == [wire.requestID] && peer.contextRequests == 0 && proofs.calls.isEmpty)
            let action = kind.isLocal ? "local-reply" : "messages"
            #expect(peer.initialPaths == ["/api/v1/chats/\(id.uuidString)/\(action)"])
            let receipt = ChatSubmission.messageID(device: peer.device, chat: id, request: wire.requestID)
            #expect(workspace.state.chats.first?.messages.last?.id == receipt && peer.task.inputMessageID == receipt)
            #expect(workspace.pendingSubmission(in: id) == nil && workspace.turnSelections[id] == nil)
            #expect(peer.task.agentToolNotice == nil && peer.attempts.isEmpty)
            await workspace.cancel(peer.task.id)
        }
    }
}
#endif
