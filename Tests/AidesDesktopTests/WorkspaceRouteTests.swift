#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

// The serialized desktop transport fixture records the actual POST and the
// readback separately. No provider or device service runs in these tests.
extension MessageLocationTests {
    @Test func workspaceRouteDisconnectDrainsLeasedWorkAndRejectsLateRegistration() async throws {
        try await withToolHost(.mlx, local: false, loopback: false) { workspace, _, _, _, _, _ in
            let client = try workspace.authenticated()
            let lease = try #require(client.requests)
            let started = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
            var events = started.stream.makeAsyncIterator()
            let pending = Task {
                try await lease.run {
                    await withCheckedContinuation { started.continuation.yield($0) }
                }
            }
            let finish = try #require(await events.next())
            workspace.stopTestPeer()
            var released = false
            let release = Task { @MainActor in
                released = true
                finish.resume()
            }
            await lease.drain()
            #expect(released)
            await release.value
            do {
                try await pending.value
                Issue.record("A late reply survived disconnect.")
            } catch is CancellationError {}
            do {
                try await lease.run { () -> Void in Issue.record("A registration started after disconnect.") }
                Issue.record("The disconnected lease accepted new work.")
            } catch is CancellationError {}
        }
    }

    @Test(arguments: [false, true], [false, true])
    func workspaceRouteChangedRetryOnlyReadsOldReceipt(_ reconnect: Bool, edited: Bool) async throws {
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        let chat = peer.chat.id
        let other = ModelProfile(name: "Second", kind: .mlx, endpoint: "", model: "second", downloadAvailable: true)
        peer.state.models.append(other)
        peer.state.supportsLocalSolo = true
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        peer.waitForRestart = reconnect
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        try await workspace.withTestTransport(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []), device: peer.device)
            workspace.files.stop()
            let first = try #require(ChatModelRoute(peer.model, in: workspace.state))
            workspace.chatRoutesSeen[chat] = first
            peer.offlineReadback = true
            peer.loseAcknowledgement = true
            let text = "Translate this phrase."
            try #require(await !workspace.send(text, in: chat, modelID: first.modelID, approveCloud: true))
            let pending = try #require(workspace.pendingSubmission(in: chat))
            try #require(pending.receipt == nil && peer.readFailures > 0)
            let receipt = ChatSubmission.messageID(device: peer.device, chat: chat, request: pending.request)
            try #require(peer.chat.messages.last?.id == receipt && peer.state.tasks.first?.modelID == first.modelID)

            peer.state.chats[0].modelID = other.id
            peer.state.tasks[0].status = .completed
            peer.state.revision += 1
            if reconnect {
                let old = workspace.connectionRevision
                let clock = ContinuousClock()
                let deadline = clock.now + .seconds(5)
                while peer.resumeChanges == nil && clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                let resume = try #require(peer.resumeChanges)
                let cursor = SyncCursor(workspaceID: peer.cursor.workspaceID, generation: UUID(), position: 0)
                peer.waitForRestart = false
                peer.restart = SyncBootstrap(state: peer.state, cursor: cursor, progress: [])
                try resume()
                peer.resumeChanges = nil
                while workspace.connectionRevision == old && clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                workspace.files.stop()
                try #require(workspace.connectionRevision > old && peer.restart == nil)
                try #require(workspace.pendingSubmission(in: chat)?.receipt?.id == receipt)
            } else {
                // The other picker has updated but the receipt has not synced.
                workspace.state.chats[0].modelID = other.id
                peer.offlineReadback = false
            }
            let selectedRoute: ChatModelRoute = try #require(ChatModelRoute(other, in: workspace.state))
            workspace.chatRoutesSeen[chat] = selectedRoute
            let draft = edited ? text + " Keep it short." : text
            let sent = await workspace.send(draft, in: chat, modelID: other.id, approveCloud: false)
            #expect(!sent)
            #expect(workspace.pendingSubmission(in: chat)?.receipt?.id == receipt)
            #expect(peer.initialSubmissions == [pending.request] && peer.attempts.isEmpty)
            #expect(!workspace.dismissSubmission(in: chat, request: UUID()))
            try #require(workspace.dismissSubmission(in: chat, request: pending.request))
            #expect(workspace.pendingSubmission(in: chat) == nil && peer.initialBodies.count == 1)
        }
    }

    @Test func workspaceRouteTimeoutKeepsRequestAcrossEditedDraft() async throws {
        try await withToolHost(.openAI, local: false, loopback: false) { workspace, peer, _, _, _, _ in
            let chat = peer.chat.id
            let text = "Check the date."
            peer.initialRejection = 408
            try #require(await !workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: true))
            let pending = try #require(workspace.pendingSubmission(in: chat))
            try #require(pending.receipt == nil && peer.initialSubmissions == [pending.request])
            peer.initialRejection = nil
            #expect(await !workspace.send(text + " Revised.", in: chat, modelID: peer.model.id, approveCloud: true))
            #expect(peer.initialSubmissions == [pending.request])
            try #require(await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: true))
            #expect(peer.initialSubmissions == [pending.request, pending.request])
            #expect(peer.chat.messages.count == 1 && workspace.pendingSubmission(in: chat) == nil)
        }
    }

    @Test(arguments: [ProviderKind.openAI, .mlx])
    func workspaceRouteLegacyMessageOnlyCannotIgnoreExecutionBudget(_ kind: ProviderKind) async throws {
        try await withToolHost(kind, local: false, loopback: false) { workspace, peer, target, _, _, _ in
            let chat = peer.chat.id
            let text = "Check this date."
            let options = ContextOptions(revision: 8, items: [], supportsMessageOnly: true)
            peer.contextOptions = options
            let plain = target.messageOnlySelection(options.revision)
            var limited = plain
            limited.executionTokenLimit = 65_536
            workspace.turnSelections[chat] = limited
            for version in [3, nil] as [Int?] {
                workspace.state.inputPolicyVersion = version
                peer.state.inputPolicyVersion = version
                #expect(!workspace.acceptsInput(limited))
                #expect(await !workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: !kind.isLocal))
                #expect(peer.initialBodies.isEmpty && workspace.pendingSubmission(in: chat) == nil)
                #expect(ChatReviewBaseline(limited).matches(workspace.turnSelections[chat]))
            }
            workspace.turnSelections[chat] = plain
            try #require(await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: !kind.isLocal))
            #expect(peer.initialPaths == ["/api/v1/chats/\(chat.uuidString)/message-only"])
        }
    }

    @Test func workspaceRouteRetryKeepsTheReviewedExecutionBudget() async throws {
        try await withToolHost(.openAI, local: false, loopback: false) { workspace, peer, target, options, _, _ in
            let chat = peer.chat.id
            var selection = target.initialSelection(options.revision)
            selection.executionTokenLimit = 65_536
            workspace.turnSelections[chat] = selection
            let text = "Check the date."
            peer.initialRejection = 408
            try #require(await !workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: true))
            let pending = try #require(workspace.pendingSubmission(in: chat))
            peer.initialRejection = nil
            workspace.turnSelections[chat]?.executionTokenLimit = nil
            #expect(await !workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: true))
            #expect(peer.initialSubmissions == [pending.request])
            workspace.turnSelections[chat] = selection
            try #require(await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: true))
            #expect(peer.initialSubmissions == [pending.request, pending.request])
            struct Request: Decodable { let selection: TurnSelection }
            for payload in peer.initialBodies {
                let sent = try AppJSON.decoder().decode(Request.self, from: payload)
                #expect(sent.selection.executionTokenLimit == selection.executionTokenLimit)
            }
        }
    }

    @Test func workspaceRouteTeamMenuCannotReplaceSoloSupport() async throws {
        try await withToolHost(.mlx, local: false, loopback: false) { workspace, peer, target, _, _, _ in
            var options = ContextOptions(revision: 17, items: [])
            options.subagentVersion = 1
            options.sharedSubagentVersion = 2
            peer.contextOptions = options
            workspace.state.supportsLocalSolo = false
            let text = "Summarize the two dates."
            let chat = peer.chat.id
            #expect(await !workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: false))
            #expect(peer.contextRequests == 1 && peer.initialBodies.isEmpty)
            workspace.state.supportsLocalSolo = true
            try #require(await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: false))
            #expect(peer.initialPaths == ["/api/v1/chats/\(chat.uuidString)/local-reply"])
            struct Request: Decodable { let expectedRoute: ChatModelRoute; let selection: TurnSelection? }
            let payload = try #require(peer.initialBodies.first)
            let sent = try AppJSON.decoder().decode(Request.self, from: payload)
            #expect(sent.expectedRoute == target.route && sent.selection == nil)
        }
    }

    @Test(arguments: [ProviderKind.openAI, .chatGPT])
    func workspaceRouteOldSendCannotAdoptReselectedAccount(_ kind: ProviderKind) async throws {
        try await withToolHost(kind, local: false, loopback: false) { workspace, peer, target, _, _, _ in
            let chat = peer.chat.id
            let original = workspace.submissionApproval(for: peer.chat)
            let i = try #require(peer.state.cloudConnections?.firstIndex { $0.id == target.route.connectionID })
            let revision = try #require(target.route.credentialRevision)
            peer.state.cloudConnections?[i].credentialRevision = revision + 1
            workspace.state = peer.state
            let updated = try #require(ChatModelRoute(peer.model, in: workspace.state))
            try #require(updated != target.route && updated.modelID == target.route.modelID)
            workspace.chatRoutesSeen[chat] = updated
            let text = "Translate the label."
            let stale = await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: true, approval: original)
            #expect(!stale && peer.initialBodies.isEmpty && workspace.pendingSubmission(in: chat) == nil)
            let confirmed = workspace.submissionApproval(for: peer.chat)
            try #require(await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: true, approval: confirmed))
            struct Request: Decodable { let expectedRoute: ChatModelRoute }
            let body = try #require(peer.initialBodies.first)
            let sent = try AppJSON.decoder().decode(Request.self, from: body)
            #expect(peer.initialBodies.count == 1 && sent.expectedRoute == updated)
        }
    }

    @Test(arguments: [ProviderKind.openAI, .chatGPT, .mlx], [false, true])
    func workspaceRouteRetryRechecksTheRecipient(_ kind: ProviderKind, delivered: Bool) async throws {
        try await withToolHost(kind, local: false, loopback: false) { workspace, peer, target, _, _, _ in
            let chat = peer.chat.id
            let text = "把「只在本机」翻译成英文。"
            let cloud = !kind.isLocal
            workspace.state.inputPolicyVersion = 3
            #expect(await !workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: cloud))
            #expect(peer.initialBodies.isEmpty)
            workspace.state.inputPolicyVersion = AppState.currentInputPolicy
            peer.offlineReadback = true
            peer.loseAcknowledgement = true
            try #require(await !workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: cloud))
            let request = try #require(workspace.pendingSubmission(in: chat)?.request)
            try #require(peer.initialSubmissions == [request] && peer.readFailures > 0)

            // The client only discovers this change on GET /state during
            // the retry. An exact receipt wins, a missing receipt cannot
            // authorize another POST against a changed destination.
            if !delivered {
                peer.state.chats[0].messages = []
                peer.state.tasks = []
            }
            if cloud {
                let i = try #require(peer.state.cloudConnections?.firstIndex { $0.id == target.route.connectionID })
                let revision = try #require(target.route.credentialRevision)
                peer.state.cloudConnections?[i].credentialRevision = revision + 1
            } else {
                let other = ModelProfile(name: "Second", kind: .mlx, endpoint: "", model: "second", downloadAvailable: true)
                peer.state.models.append(other)
                peer.state.chats[0].modelID = other.id
            }
            peer.state.revision += 1
            peer.offlineReadback = false
            let accepted = await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: cloud)
            #expect(accepted == delivered)
            #expect(peer.initialSubmissions == [request])
            #expect(workspace.pendingSubmission(in: chat)?.request == (delivered ? nil : request))
            #expect(workspace.state.revision == peer.state.revision)
        }
    }

    @Test(arguments: [ChatFollowUpMode.queue, .steer])
    func workspaceRouteFollowUpMustMatchPicker(_ mode: ChatFollowUpMode) async throws {
        try await withToolHost(.mlx, local: false, loopback: false) { workspace, peer, target, _, _, _ in
            let other = ModelProfile(name: "Second", kind: .mlx, endpoint: "", model: "second", downloadAvailable: true)
            peer.state.models.append(other)
            peer.beginNext("Check the quantities.")
            workspace.state = peer.state
            let chat = peer.chat.id
            let live = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                                                      workspaceID: workspace.currentWorkspaceID, route: target.route))
            let text = "Also compare these two totals."
            let selectedRoute: ChatModelRoute = try #require(ChatModelRoute(other, in: workspace.state))
            workspace.chatRoutesSeen[chat] = selectedRoute
            #expect(await !workspace.sendFollowUp(text, to: live, mode: mode))
            #expect(peer.attempts.isEmpty && workspace.pendingFollowUps[chat] == nil)
            workspace.chatRoutesSeen[chat] = target.route
            try #require(await workspace.sendFollowUp(text, to: live, mode: mode))
            #expect(peer.attempts.count == 1 && peer.attempts.first?.expectedRoute == target.route)
        }
    }
}

extension SubagentComparisonDesktopTests {
    @Test(arguments: [false, true], [false, true])
    func workspaceRouteTeamConsentOnlyTravelsOnReviewedRetry(_ local: Bool, document: Bool) async throws {
        try await isolated(local: local, hostLocal: false) { peer in
            let workspace = peer.workspace
            let chat = peer.chat.id
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            workspace.chatRoutesSeen[chat] = target.route
            let item = TurnOption(UUID(), .reference, "Dates", "Synthetic", eligible: true)
            var options = ContextOptions(revision: 7, items: [item])
            options.subagentVersion = 1
            options.sharedSubagentVersion = 2
            if document {
                var draft = target.initialSelection(options.revision)
                draft.documents = [item.id]
                draft.approved = [item.id]
                workspace.turnSelections[chat] = draft
            }
            let text = "Check the dates and the totals."
            let previous = workspace.turnSelections[chat]
            let baseline = ChatReviewBaseline(previous)
            let request = ChatTeamRequest(target: target, original: text, recipient: peer.model.name,
                approval: workspace.submissionApproval(for: peer.chat), location: .transcript,
                protection: .init(), localHost: false, previous: previous, shown: options)
            if document {
                var unseen = request
                unseen.shown = nil
                guard case .unavailable = unseen.review(chat: peer.chat, options: options) else {
                    Issue.record("A selected document requires a matching catalog preview.")
                    return
                }
            }
            var old = options
            old.sharedSubagentVersion = 1
            guard case .unavailable = request.review(chat: peer.chat, options: old),
                  case .shared(let review) = request.review(chat: peer.chat, options: options) else {
                Issue.record("Only the current capability may open a continuing team review.")
                return
            }
            #expect(peer.bodies.isEmpty && baseline.matches(workspace.turnSelections[chat]))
            peer.outcome = .timeout
            try #require(await !peer.sendShared(review))
            let pending = try #require(workspace.pendingSubmission(in: chat))
            try #require(pending.receipt == nil && baseline.matches(workspace.turnSelections[chat]))
            let sent = try #require(peer.submissions.first)
            #expect(sent.requestID == pending.request && sent.expectedRoute == target.route)
            #expect(sent.approveCloud == !local && sent.text == text)
            #expect(sent.selection.lookup && sent.selection.subagents == true && sent.selection.delivery == nil)
            #expect(sent.selection.documents == (document ? [item.id] : []))
            #expect(sent.selection.sharedSubagentInput == SharedSubagentInput(text, continuing: true))
            #expect(sent.selection.sharedSubagentInput != SharedSubagentInput(text))

            // Changing the staged sources cannot be authorized by the previous
            // review, even though the outgoing temporary selection still exists.
            workspace.turnSelections[chat] = target.messageOnlySelection(options.revision)
            peer.outcome = .ok
            #expect(await !peer.sendShared(review))
            #expect(peer.submissions.count == 1 && workspace.pendingSubmission(in: chat)?.request == pending.request)
            workspace.turnSelections[chat] = previous
            guard case .shared(let renewed) = request.review(chat: peer.chat, options: options) else {
                Issue.record("Could not renew the original review.")
                return
            }
            try #require(await peer.sendShared(renewed))
            #expect(peer.submissions.map(\.requestID) == [pending.request, pending.request])
            #expect(peer.messagePaths.allSatisfy { $0.hasSuffix("/shared-checks") })
            #expect(workspace.pendingSubmission(in: chat) == nil && workspace.turnSelections[chat] == nil)
        }
    }
}
#endif
