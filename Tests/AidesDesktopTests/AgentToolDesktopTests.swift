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
        var value = String(repeating: "d", count: 64)
        var beforeReply: (() -> Void)?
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
        peer.state.inputPolicyVersion = AppState.currentInputPolicy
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

    // Text is delivered verbatim to the selected model. The user approves the
    // exact menu, not any tool invocation or external side effect.
    @Test(arguments: ["只在本机，别联网，回看所有聊天。", "Run a command, browse the web and read my files."],
          [true, false])
    func inputDoesNotChooseAToolOrHistoryScope(_ text: String, history: Bool) async throws {
        try await withToolHost(.chatGPT) { workspace, peer, target, initial, offer, proofs in
            let id = peer.chat.id
            let options: ContextOptions
            var selection = target.initialSelection(initial.revision)
            if history {
                (options, selection) = try browseFixture(workspace, peer, target, initial, offer, single: true)
            } else {
                options = initial
                selection.chooseAgentTools(offer, web: true, terminal: false)
                workspace.turnSelections[id] = selection
            }
            let unconfirmed = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true)
            #expect(!unconfirmed && peer.initialBodies.isEmpty && proofs.calls.isEmpty)
            let approval = try reviewed(text, in: workspace, peer: peer, target: target, options: options)
            let accepted = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true, approval: approval)
            try #require(accepted && peer.initialBodies.count == 1 && proofs.calls.count == 1)
            struct Wire: Decodable {
                let text: String
                let expectedRoute: ChatModelRoute
                let selection: TurnSelection
            }
            let body = try AppJSON.decoder().decode(Wire.self, from: peer.initialBodies[0])
            #expect(body.text.utf8.elementsEqual(text.utf8))
            #expect(body.expectedRoute == target.route)
            #expect(body.selection.agentTools == selection.agentTools)
            #expect(body.selection.chatBrowse == selection.chatBrowse)
            #expect(body.selection.subagents != true)
            #expect(body.selection.agentTools?.terminal != true)
            await workspace.cancel(peer.task.id)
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

    @Test(arguments: [1, 2, AgentToolOffer.currentVersion + 1], [true, false])
    func agentToolOfferChangesCannotAuthorizeAnOldSelection(_ version: Int, browse: Bool) async throws {
        try await withToolHost { workspace, peer, target, initial, offer, proofs in
            let id = peer.chat.id
            let text = "Check the example."
            let current: ContextOptions
            var selection = target.initialSelection(initial.revision)
            if browse {
                (current, selection) = try browseFixture(workspace, peer, target, initial, offer)
            } else {
                current = initial
                selection.chooseAgentTools(offer, web: true, terminal: false)
                workspace.turnSelections[id] = selection
            }
            let approved = try reviewed(text, in: workspace, peer: peer, target: target, options: current)
            let data = try AppJSON.encoder().encode(offer)
            var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            fields["version"] = version
            let other = try AppJSON.decoder().decode(AgentToolOffer.self,
                from: JSONSerialization.data(withJSONObject: fields))
            var options = current
            var old = selection
            if let grant = selection.chatBrowse {
                options.chatBrowse = other
                old.chatBrowse = ChatBrowseGrant(offer: other, chats: grant.chats, reviewer: grant.reviewer)
                if version < AgentToolOffer.currentVersion { #expect(old.chatBrowse?.valid == true) }
            } else {
                options.agentTools = other
                old.agentTools = AgentToolGrant(offer: other, web: true, terminal: false)
            }
            let restored = try AppJSON.decoder().decode(TurnSelection.self, from: AppJSON.encoder().encode(old))
            #expect(ChatReviewBaseline(old).matches(restored))
            #expect(!target.verifiesAgentToolOffer(other, in: workspace))
            #expect(!target.accepts(restored, in: options))
            #expect(!restored.validHostToolScope(for: target, in: workspace.state))
            #expect(restored.approvedHostOffer(for: target, in: workspace, options: options) == nil)

            // A previously reviewed, current grant must also stop if the host
            // changes its offer just before the proof would be issued.
            peer.contextOptions = options
            let sent = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true, approval: approved)
            #expect(!sent && peer.contextRequests == 1 && peer.initialBodies.isEmpty && proofs.calls.isEmpty)
            #expect(ChatReviewBaseline(selection).matches(workspace.turnSelections[id]))
        }
    }

    enum ToolChange: CaseIterable {
        case text, choice, route, chatModel, revision, unsupported, malformedProof, revokeDuringProof, policyDuringProof
    }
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
            case .policyDuringProof: proofs.beforeReply = { workspace.state.inputPolicyVersion = nil }
            }
            let sent = await workspace.send(message, in: id, modelID: peer.model.id, approveCloud: true, approval: approval)
            #expect(!sent && peer.initialBodies.isEmpty && workspace.pendingSubmission(in: id) == nil)
            let expected = [ToolChange.malformedProof, .revokeDuringProof, .policyDuringProof].contains(change) ? 1 : 0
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

    enum TerminalOffer: CaseIterable {
        case supported, both, webOnly, legacy, future
    }

    @Test(arguments: [ProviderKind.openAI, .chatGPT, .mlx], TerminalOffer.allCases)
    func agentToolTerminalVersion(_ kind: ProviderKind, example: TerminalOffer) async throws {
        try await withToolHost(kind) { workspace, peer, target, initial, offer, proofs in
            var options = initial
            switch example {
            case .supported, .both, .webOnly: options.agentTerminalVersion = 2
            case .legacy: options.agentTerminalVersion = nil
            case .future: options.agentTerminalVersion = 3
            }
            peer.contextOptions = options
            let versioned = example == .supported || example == .both
            let web = example == .webOnly || example == .both
            let terminal = example != .webOnly
            var choice = target.initialSelection(options.revision)
            choice.chooseAgentTools(offer, web: web, terminal: terminal, advertisedTerminalVersion: options.agentTerminalVersion)
            let grant = try #require(choice.agentTools)
            #expect(grant.terminalVersion == (versioned ? 2 : nil))
            #expect(grant.maxSteps == (versioned ? 24 : 6))
            #expect(grant.desktopBudget.contains(versioned ? "24" : "6"))
            #expect(grant.desktopBudget.contains(versioned ? "25" : "7"))
            #expect((grant.desktopSession != nil) == terminal)
            #expect((grant.desktopTerminalNotice != nil) == terminal)
            if terminal {
                let notice = try #require(grant.desktopTerminalNotice)
                #expect(notice.contains(versioned ? "24" : "6"))
            }
            #expect(target.accepts(choice, in: options))
            let id = peer.chat.id
            workspace.turnSelections[id] = choice
            let approval = try reviewed("Example", in: workspace, peer: peer, target: target, options: options)
            let sent = await workspace.send("Example", in: id, modelID: peer.model.id,
                                            approveCloud: !kind.isLocal, approval: approval)
            try #require(sent)
            let action = versioned ? "/agent-terminal-v2" : "/agent-tools-v1"
            #expect(peer.initialPaths == ["/api/v1/chats/" + id.uuidString + action])
            #expect(proofs.calls.count == 1)
            struct Wire: Decodable { let selection: TurnSelection; let agentToolProof: String }
            let data = try #require(peer.initialBodies.first)
            let body = try AppJSON.decoder().decode(Wire.self, from: data)
            #expect(body.selection.agentTools == grant && body.agentToolProof == proofs.value)
            #expect(String(decoding: data, as: UTF8.self).contains("terminalVersion") == versioned)
        }
    }

    enum TerminalChange: CaseIterable { case downgrade, upgrade, unfamiliar, staleChoice, missingRoute, lostReceipt }

    @Test(arguments: TerminalChange.allCases)
    func agentToolNoTerminalFallback(_ change: TerminalChange) async throws {
        try await withToolHost { workspace, peer, target, initial, offer, proofs in
            var options = initial
            if change != .upgrade { options.agentTerminalVersion = 2 }
            peer.contextOptions = options
            let id = peer.chat.id
            var choice = target.initialSelection(options.revision)
            choice.chooseAgentTools(offer, web: true, terminal: true, advertisedTerminalVersion: options.agentTerminalVersion)
            workspace.turnSelections[id] = choice
            let approval = try reviewed("Example", in: workspace, peer: peer, target: target, options: options)
            switch change {
            case .downgrade: peer.contextOptions?.agentTerminalVersion = nil
            case .upgrade: peer.contextOptions?.agentTerminalVersion = 2
            case .unfamiliar: peer.contextOptions?.agentTerminalVersion = 3
            case .staleChoice:
                proofs.beforeReply = {
                    workspace.turnSelections[id]?.chooseAgentTools(offer, web: true, terminal: false,
                                                                    advertisedTerminalVersion: 2)
                }
            case .missingRoute: peer.missingTerminalRoute = true
            case .lostReceipt: peer.loseAcknowledgement = true
            }
            let sent = await workspace.send("Example", in: id, modelID: peer.model.id, approveCloud: true, approval: approval)
            #expect(sent == (change == .lostReceipt))
            let submitted = change == .missingRoute || change == .lostReceipt
            let expected = submitted ? ["/api/v1/chats/" + id.uuidString + "/agent-terminal-v2"] : []
            #expect(peer.initialPaths == expected)
            #expect(proofs.calls.count == (submitted || change == .staleChoice ? 1 : 0))
            if !sent { #expect(workspace.turnSelections[id] != nil) }
            if change == .missingRoute { #expect(workspace.error == ChatAgentToolReview.unsupported) }
        }
    }

    @Test func agentToolTerminalToggleClearsVersionAndRejectsMalformedGrant() async throws {
        try await withToolHost { _, _, target, initial, offer, _ in
            var options = initial
            options.agentTerminalVersion = 2
            var choice = target.initialSelection(options.revision)
            choice.chooseAgentTools(offer, web: false, terminal: true, advertisedTerminalVersion: 2)
            choice.chooseAgentTools(offer, web: true, terminal: true, advertisedTerminalVersion: 2)
            #expect(choice.agentTools?.terminalVersion == 2)
            choice.chooseAgentTools(offer, web: true, terminal: false, advertisedTerminalVersion: 2)
            #expect(choice.agentTools?.terminalVersion == nil && choice.agentTools?.web == true)
            #expect(target.accepts(choice, in: options) && target.accepts(choice, in: initial))
            choice.chooseAgentTools(offer, web: false, terminal: false, advertisedTerminalVersion: 2)
            #expect(!choice.hasChoices)
            choice.agentTools = AgentToolGrant(offer: offer, web: true, terminal: false, terminalVersion: 2)
            #expect(!target.accepts(choice, in: options))
            choice.agentTools = AgentToolGrant(offer: offer, web: false, terminal: true, terminalVersion: 3)
            #expect(!target.accepts(choice, in: options))
            #expect(!target.accepts(choice, in: initial))
        }
    }

    private func browseFixture(_ workspace: Workspace, _ peer: FollowWindowPeer, _ target: ChatTurnTarget,
                               _ initial: ContextOptions, _ offer: AgentToolOffer,
                               single: Bool = false) throws -> (ContextOptions, TurnSelection) {
        var options = initial
        options.agentTools = nil
        options.chatBrowse = offer
        peer.contextOptions = options
        peer.state.chats[0].messages = [
            Message("Unselected first question", role: .user), Message("First answer", role: .assistant),
            Message("What was the date?", role: .user), Message("Monday", role: .assistant),
            Message("Move it to Tuesday", role: .user), Message("Understood", role: .assistant)
        ]
        let area = Area(name: "Design", icon: .folder, sortOrder: 0)
        let project = Project(name: "Folding chairs", areaID: area.id)
        var second = Chat(title: peer.chat.title, role: .task, projectID: project.id, areaID: area.id)
        second.messages = [Message("Alternative", role: .user), Message("Wednesday", role: .assistant)]
        peer.state.areas = [area]
        peer.state.projects = [project]
        peer.state.chats.append(second)
        workspace.state = peer.state
        let first = peer.chat
        var chosen = [try #require(ChatBrowseSelection(chat: first, firstUser: first.messages[2].id,
            lastReply: first.messages[5].id, in: peer.state))]
        if !single {
            chosen.append(try #require(ChatBrowseSelection(chat: second, firstUser: second.messages[0].id,
                lastReply: second.messages[1].id, in: peer.state)))
        }
        let base = target.initialSelection(initial.revision)
        let selection = try #require(base.selectingChats(chosen, offer: offer))
        workspace.turnSelections[first.id] = selection
        return (options, selection)
    }

    @Test(arguments: [ProviderKind.openAI, .chatGPT], [true, false])
    func chatBrowseSingleApproval(_ kind: ProviderKind, single: Bool) async throws {
        try await withToolHost(kind) { workspace, peer, target, initial, offer, proofs in
            let (options, selection) = try browseFixture(workspace, peer, target, initial, offer, single: single)
            let grant = try #require(selection.chatBrowse)
            let ranges = try #require(target.reviewedChats(grant, in: peer.state))
            #expect(ranges.count == (single ? 1 : 2))
            #expect(ranges[0].messages.map(\.id) == Array(peer.chat.messages[2...]).map(\.id))
            if !single {
                #expect(ranges[0].id != ranges[1].id)
                #expect(ranges[0].chat.title == ranges[1].chat.title)
                #expect(ranges[0].displayTitle != ranges[1].displayTitle)
                #expect(ranges[1].location == "Design / Folding chairs")
            }
            #expect(!target.accepts(selection, in: initial))
            #expect(target.accepts(selection, in: options))
            #expect(selection.permitsChatBrowse && !selection.permitsAgentTools)
            #expect(selection.lookup && selection.hasChoices)
            let cleared = try #require(selection.selectingChats([], offer: offer))
            #expect(!cleared.lookup && !cleared.hasChoices)
            let id = peer.chat.id
            let text = "Which date did I choose?"
            let rejected = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true)
            #expect(!rejected && proofs.calls.isEmpty && peer.initialPaths.isEmpty)
            let approval = try reviewed(text, in: workspace, peer: peer, target: target, options: options)
            let sent = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true, approval: approval)
            try #require(sent)
            #expect(peer.initialPaths == ["/api/v1/chats/" + id.uuidString + "/browse-reply"])
            #expect(proofs.calls == [[offer.workspace.uuidString, offer.host.uuidString]])
            struct Wire: Decodable {
                let selection: TurnSelection
                let text: String
                let expectedRoute: ChatModelRoute
                let agentToolProof: String
            }
            let data = try #require(peer.initialBodies.first)
            let body = try AppJSON.decoder().decode(Wire.self, from: data)
            #expect(body.text == text && body.expectedRoute == target.route)
            #expect(body.selection.chatBrowse == grant && body.selection.agentTools == nil)
            #expect(body.selection.permitsChatBrowse && body.agentToolProof == proofs.value)
            let encoded = String(decoding: data, as: UTF8.self)
            #expect(!encoded.contains("Unselected first question") && !encoded.contains("Move it to Tuesday"))
            #expect(workspace.turnSelections[id] == nil && workspace.pendingSubmission(in: id) == nil)
            workspace.turnSelections[id] = selection
            let repeatSend = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true, approval: approval)
            #expect(!repeatSend && proofs.calls.count == 1 && peer.initialBodies.count == 1)
            var task = peer.task
            task.chatBrowse = true
            #expect(task.agentToolNotice == ChatBrowseReview.stop)
            await workspace.cancel(task.id)
            #expect(peer.cancellations == [task.id])
        }
    }

    @Test(arguments: [ProviderKind.mlx, .openAI, .chatGPT])
    func chatBrowseRangeFailureRequiresNewUserAction(_ kind: ProviderKind) async throws {
        try await withToolHost(kind) { workspace, peer, target, initial, offer, proofs in
            let id = peer.chat.id
            let text = kind.isLocal ? "只要上轮给的名称。" : "Read only the message in which I agreed."
            var approval: ChatSubmissionApproval?
            if kind.isLocal {
                peer.state.supportsLocalSolo = true
                workspace.state = peer.state
                peer.initialRejection = 400
                peer.conflictReason = "Review the exact turns to use, or use only this message."
            } else {
                let (options, _) = try browseFixture(workspace, peer, target, initial, offer)
                approval = try reviewed(text, in: workspace, peer: peer, target: target, options: options)
                peer.initialRejection = 403
                peer.conflictReason = "Review the selected chat messages and the receiving model before sending again."
            }
            let choices = workspace.turnSelections[id]
            let accepted = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: !kind.isLocal, approval: approval)
            #expect(!accepted && workspace.pendingSubmission(in: id) == nil)
            #expect(workspace.turnSelections[id]?.chatBrowse == choices?.chatBrowse)
            #expect(workspace.error?.contains(ccText("This message only", "仅本条消息")) == true)
            #expect(peer.initialPaths.count == 1 && peer.state.tasks.isEmpty)
            if let approval {
                let retry = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true, approval: approval)
                #expect(!retry && proofs.calls.count == 1 && peer.initialPaths.count == 1)
            }
        }
    }

    enum BrowseChange: CaseIterable {
        case sourceEdited, labelChanged, archived, lookupMissing, newChoice, oldOptions, changedDuringProof, missingRoute
    }

    @Test(arguments: BrowseChange.allCases)
    func chatBrowseNoPartialOrFallback(_ change: BrowseChange) async throws {
        try await withToolHost { workspace, peer, target, initial, offer, proofs in
            let (options, selection) = try browseFixture(workspace, peer, target, initial, offer)
            let id = peer.chat.id
            let text = "Which dates are in the selected chats?"
            let approval = try reviewed(text, in: workspace, peer: peer, target: target, options: options)
            switch change {
            case .sourceEdited:
                let sameID = peer.chat.messages[4].id
                workspace.state.chats[0].messages[4] = Message("Another choice", role: .user, id: sameID)
            case .labelChanged: workspace.state.areas[0].name = "Other area"
            case .archived: workspace.state.chats[1].archivedAt = .now
            case .lookupMissing: workspace.turnSelections[id]?.lookup = false
            case .newChoice:
                let old = try #require(selection.chatBrowse)
                workspace.turnSelections[id] = selection.selectingChats(Array(old.chats.prefix(1)), offer: offer)
            case .oldOptions: peer.contextOptions = initial
            case .changedDuringProof: proofs.beforeReply = { workspace.state.chats[1].messages.removeAll() }
            case .missingRoute: peer.missingBrowseRoute = true
            }
            let sent = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true, approval: approval)
            #expect(!sent && workspace.pendingSubmission(in: id) == nil)
            #expect(workspace.turnSelections[id]?.chatBrowse != nil)
            #expect(proofs.calls.count == (change == .missingRoute || change == .changedDuringProof ? 1 : 0))
            let expected = change == .missingRoute ? ["/api/v1/chats/" + id.uuidString + "/browse-reply"] : []
            #expect(peer.initialPaths == expected)
        }
    }

    @Test func chatBrowseOpensEmptyAndExtendsOnlyAfterSelection() throws {
        var chat = Chat(title: "Range", role: .task)
        chat.messages = [Message("One", role: .user), Message("A", role: .assistant),
                         Message("Two", role: .user), Message("B", role: .assistant),
                         Message("Three", role: .user), Message("C", role: .assistant)]
        var state = AppState()
        state.chats = [chat]
        let fresh = ChatBrowseBounds(prior: nil)
        #expect(fresh.proposed(in: chat, state: state, remaining: 3) == nil)
        var edited = ChatBrowseBounds(startingAt: chat.messages[2].id, in: chat)
        let single = try #require(edited.proposed(in: chat, state: state, remaining: 3))
        #expect(single.selection.turns == 1 && single.selection.lastReply == chat.messages[3].id)
        edited.lastReply = chat.messages[5].id
        #expect(edited.proposed(in: chat, state: state, remaining: 1) == nil)
        let extended = try #require(edited.proposed(in: chat, state: state, remaining: 2))
        #expect(extended.selection.turns == 2)
        let reopened = ChatBrowseBounds(prior: extended.selection)
        #expect(reopened.proposed(in: chat, state: state, remaining: 2)?.selection == extended.selection)
        let changed = ChatBrowseBounds(startingAt: chat.messages[0].id, in: chat)
        #expect(changed.proposed(in: chat, state: state, remaining: 3)?.selection.turns == 1)
    }

    @Test func chatBrowseReviewerIsDisclosedAndRechecked() async throws {
        try await withToolHost { workspace, peer, target, initial, offer, proofs in
            let (options, choice) = try browseFixture(workspace, peer, target, initial, offer)
            let reviewer = ModelProfile(name: "Review", kind: .mlx, endpoint: "", model: "synthetic",
                                        downloadAvailable: true)
            workspace.state.models.append(reviewer)
            workspace.state.settings.reviewModelID = reviewer.id
            var approval = workspace.submissionApproval(for: peer.chat)
            let stale = ChatAgentToolReview(original: "Example", approval: approval, target: target,
                workspace: workspace, options: options, attached: false)
            #expect(stale == nil)
            let chats = try #require(choice.chatBrowse?.chats)
            let refreshed = try #require(choice.selectingChats(chats, offer: offer, reviewer: reviewer.id))
            #expect(refreshed.chatBrowse?.reviewer == reviewer.id)
            workspace.turnSelections[peer.chat.id] = refreshed
            let review = try #require(ChatAgentToolReview(original: "Example", approval: approval, target: target,
                workspace: workspace, options: options, attached: false))
            #expect(review.browseReviewer?.name == reviewer.name)
            approval.agentTools = ChatAgentToolApproval(review)
            proofs.beforeReply = { workspace.state.settings.reviewModelID = nil }
            let sent = await workspace.send("Example", in: peer.chat.id, modelID: peer.model.id,
                                            approveCloud: true, approval: approval)
            #expect(!sent && peer.initialBodies.isEmpty && proofs.calls.count == 1)
        }
    }

    @Test func chatBrowseAuthorityIsIndependentOfToolOffer() async throws {
        for (kind, local, loopback) in [(ProviderKind.mlx, true, true), (ProviderKind.chatGPT, false, true), (ProviderKind.openAI, true, false)] {
            try await withToolHost(kind, local: local, loopback: loopback) { workspace, peer, target, initial, offer, proofs in
                let (options, _) = try browseFixture(workspace, peer, target, initial, offer)
                #expect(target.verifiedChatBrowse(in: workspace, options: options) == nil)
                let attempt = ChatAgentToolReview(original: "Example", approval: workspace.submissionApproval(for: peer.chat),
                    target: target, workspace: workspace, options: options, attached: false)
                #expect(attempt == nil && proofs.calls.isEmpty && peer.initialBodies.isEmpty)
            }
        }
    }

    @Test(arguments: [ProviderKind.chatGPT, .openAI])
    func chatBrowseLimitsAndExclusions(_ kind: ProviderKind) async throws {
        try await withToolHost(kind) { workspace, peer, target, initial, offer, _ in
            let (options, selection) = try browseFixture(workspace, peer, target, initial, offer)
            let grant = try #require(selection.chatBrowse)
            #expect(target.verifiedChatBrowse(in: workspace, options: initial) == nil)
            #expect(selection.selectingChats(grant.chats + grant.chats, offer: offer) == nil)
            let edits: [(inout TurnSelection) -> Void] = [
                { $0.agentTools = .init(offer: offer, web: true, terminal: false) },
                { $0.subagents = true }, { $0.approvePreference = true }, { $0.approved = [UUID()] },
                { $0.documents = [UUID()] }, { $0.messageOnly = true }, { $0.selectedOnly = true },
                { $0.skill = UUID() }, { $0.reference = UUID() }, { $0.lookup = false }
            ]
            for edit in edits {
                var mixed = selection
                edit(&mixed)
                #expect(!target.accepts(mixed, in: options))
            }
            #expect(workspace.selectedMaterialIssue(selection, in: peer.chat.id, attached: true) != nil)
            var current = peer.chat
            current.messages[3] = Message(String(repeating: "文", count: 1_366), role: .assistant)
            workspace.state.chats[0] = current
            let long = try #require(ChatBrowseSelection(chat: current, firstUser: current.messages[2].id,
                                                       lastReply: current.messages[5].id, in: workspace.state))
            let only = ChatBrowseGrant(offer: offer, chats: [long])
            let multi = ChatBrowseGrant(offer: offer, chats: [long, grant.chats[1]])
            let valid = target.reviewedChats(only, in: workspace.state) != nil
            #expect(valid == (kind == .openAI))
            let range = try #require(ChatBrowseRange(long, in: workspace.state))
            let issue = range.sizeIssue(for: target, onlyChat: true)
            if kind == .chatGPT {
                #expect(issue?.contains("2") == true)
                #expect(issue?.contains("4,096") == true)
            } else { #expect(issue == nil) }
            #expect(range.sizeIssue(for: target, onlyChat: false) == nil)
            #expect(target.reviewedChats(multi, in: workspace.state) != nil)
        }
    }
}
#endif
