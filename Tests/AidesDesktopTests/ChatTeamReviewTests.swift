#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

// The existing private synthetic URLProtocol captures actual desktop bodies.
// No server, model, provider account or device is contacted.
extension SubagentComparisonDesktopTests {
    private func teamOptions(_ items: [TurnOption] = []) -> ContextOptions {
        var options = ContextOptions(revision: 7, items: items)
        options.subagentVersion = 1
        options.sharedSubagentVersion = 2
        options.comparisonVersion = ComparisonDelivery.reviewVersion
        options.supportsSeparateChecks = true
        return options
    }

    private func request(_ peer: ComparisonDesktopPeer, text: String, first: Bool = false,
                         protection: ComparisonDraftGuard = .init()) throws -> ChatTeamRequest {
        let workspace = peer.workspace
        let chat = try #require(first ? peer.chat : workspace.state.chats.first)
        let model = try #require(workspace.state.chatModels.first { $0.id == chat.modelID })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        workspace.chatRoutesSeen[chat.id] = target.route
        return ChatTeamRequest(target: target, original: text, recipient: model.name,
            approval: workspace.submissionApproval(for: chat),
            location: first ? .firstMessage(created: nil) : .transcript,
            protection: protection, localHost: workspace.isLocalMode, previous: workspace.turnSelections[chat.id])
    }

    @Test(arguments: [ProviderKind.mlx, .chatGPT, .openAI], [false, true])
    func continuingTeamRequiresOneReviewAndBindsTheActualRoute(_ kind: ProviderKind, _ first: Bool) async throws {
        try await isolated(newChat: first, local: kind == .mlx, hostLocal: false) { peer in
            let workspace = peer.workspace
            var chat = peer.chat
            if kind == .openAI {
                let api = CloudPreviewData.save(.openAIKey, to: &peer.state)
                let enabled = peer.state.enableCloudConnection(api)
                try #require(enabled)
                chat.modelID = try #require(peer.state.chatModels.first { $0.connectionID == api }).id
                if !first { peer.state.chats = [chat] }
                workspace.state = peer.state
            }
            let text = "  只在本机。Check both references for Orchid873.  "
            let model = try #require(workspace.state.chatModels.first { $0.id == chat.modelID })
            let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
            workspace.chatRoutesSeen[chat.id] = target.route
            let request = ChatTeamRequest(target: target, original: text, recipient: model.name,
                approval: workspace.submissionApproval(for: chat),
                location: first ? .firstMessage(created: nil) : .transcript,
                protection: .init(), localHost: workspace.isLocalMode, previous: nil)
            try #require(request.current(in: workspace, chat: chat, target: target,
                                         text: text, guardState: .init(), attached: false))
            peer.legacyOptions = teamOptions()
            let options: ContextOptions = try await workspace.authenticated().post(
                ["context", "options"], body: OptionsRequest(chat, locale: "en"))
            try #require(peer.probes.count == 1)
            let probe = try #require(JSONSerialization.jsonObject(with: peer.probes[0]) as? NSDictionary)
            #expect(Set(probe.allKeys.compactMap { $0 as? String }) == ["id", "locale"])
            #expect(!String(decoding: peer.probes[0], as: UTF8.self).contains("Orchid873"))
            guard case .shared(let review) = request.review(chat: chat, options: options) else {
                Issue.record("Current host did not offer a read-only review")
                return
            }
            #expect(workspace.turnSelections[chat.id] == nil && peer.bodies.isEmpty)
            #expect(review.approval.reviewedSelection == nil && review.limits != ChatSharedSubagentReview.scope)
            #expect((review.usageNotice == nil) == kind.isLocal)
            var accepted = review.approval
            accepted.shared = ChatSharedSubagentGrant(review)
            #expect(workspace.turnSelections[chat.id] == nil && accepted.shared?.continuing == true)
            if first {
                let opening = ChatRequest.opening(text, in: chat, id: chat.id,
                    selection: accepted.reviewedSelection, attached: false)
                #expect(!opening.automaticallyTitle)
                try #require(await workspace.createChat(opening) == chat.id)
                #expect(peer.opening?.contains("Orchid873") == false)
                // Creation does not set a model until the first message arrives.
                peer.state.chats[0].modelID = nil
                workspace.state = peer.state
            }
            peer.acceptShared = true
            let submitted = await workspace.send(text.trimmed, in: chat.id, modelID: model.id,
                approveCloud: !kind.isLocal, draftID: first ? chat.id : nil, approval: accepted)
            try #require(submitted)
            let body = try #require(peer.submissions.first)
            #expect(body.text == text.trimmed && body.expectedRoute == target.route)
            #expect(body.expectedRoute.kind == kind && body.approveCloud == !kind.isLocal)
            #expect(body.selection.lookup && body.selection.subagents == true)
            #expect(body.selection.delivery == nil && body.selection.approved.isEmpty)
            let ticket = try #require(body.selection.sharedSubagentInput)
            #expect(ticket.continuing && ticket.matches(text.trimmed) && !ticket.matches(text))
            #expect(ticket != SharedSubagentInput(text.trimmed))
            #expect(workspace.turnSelections[chat.id] == nil)
            #expect(await !workspace.send(text.trimmed, in: chat.id, modelID: model.id,
                                          approveCloud: !kind.isLocal, approval: accepted))
            #expect(peer.messagePaths == ["/api/v1/chats/\(chat.id.uuidString)/shared-checks"])
        }
    }

    @Test func continuingTeamRejectsOldMenusChangedSourcesAndRevocation() async throws {
        try await isolated { peer in
            let workspace = peer.workspace, chat = peer.chat
            let selected = TurnOption(UUID(), .reference, "Invoice", "", eligible: true, version: 2)
            let other = TurnOption(UUID(), .reference, "Unselected", "", eligible: true, version: 9)
            let options = teamOptions([other, selected])
            let target = try #require(ChatTurnTarget(workspace, chat: chat, model: peer.model))
            var pending = target.initialSelection(options.revision)
            pending.approved = [selected.id]
            pending.documents = [selected.id]
            workspace.turnSelections[chat.id] = pending
            let text = "Check only the approved material."
            var action = try request(peer, text: text)
            action.shown = options
            let replaced = TurnOption(selected.id, .reference, "Invoice", "", eligible: true, version: 3)
            let revoked = TurnOption(selected.id, .reference, "Invoice", "", eligible: false, version: 2)
            for stale in [teamOptions([other]), teamOptions([replaced]), teamOptions([revoked]),
                          teamOptions([selected, selected])] {
                guard case .unavailable = action.review(chat: chat, options: stale) else {
                    Issue.record("A replaced, ambiguous or unavailable source retained its earlier approval")
                    return
                }
            }
            #expect(action.matchesSources(teamOptions([selected])))
            for version in [nil, 0, 1, 3] as [Int?] {
                var stale = options
                stale.sharedSubagentVersion = version
                guard case .unavailable = action.review(chat: chat, options: stale) else {
                    Issue.record("Unknown host capability opened a review")
                    return
                }
            }
            guard case .shared(let review) = action.review(chat: chat, options: options) else {
                Issue.record("No review for selected material")
                return
            }
            #expect(review.materials.count == 1 && review.materials.first?.contains("Invoice") == true)
            #expect(!action.current(in: workspace, chat: chat, target: target, text: text + " ",
                                    guardState: .init(), attached: false))
            #expect(!action.current(in: workspace, chat: chat, target: target, text: text,
                                    guardState: .init(), attached: true))
            #expect(!action.current(in: workspace, chat: chat, target: nil, text: text,
                                    guardState: .init(), attached: false))
            workspace.turnSelections[chat.id] = nil
            #expect(await !peer.sendShared(review))
            workspace.turnSelections[chat.id] = pending
            workspace.files.targets[chat.id] = UUID()
            #expect(await !peer.sendShared(review))
            workspace.files.targets[chat.id] = nil
            workspace.state.inputPolicyVersion = AppState.currentInputPolicy - 1
            #expect(await !peer.sendShared(review))
            workspace.state.inputPolicyVersion = AppState.currentInputPolicy
            #expect(await !peer.sendShared(review, text: text + " changed"))
            #expect(peer.messagePaths.isEmpty)
            try #require(await peer.sendShared(review))
            let submitted = try #require(peer.submissions.last)
            #expect(submitted.selection.documents == [selected.id] && submitted.selection.approved == [selected.id])
            #expect(peer.bodies.allSatisfy { !$0.contains(other.id.uuidString) && !$0.contains("Unselected") })
        }
    }

    @Test func continuingTeamNeverBroadensAnOlderOrRestrictedSelection() async throws {
        try await isolated { peer in
            let target = try #require(ChatTurnTarget(peer.workspace, chat: peer.chat, model: peer.model))
            let options = teamOptions()
            let changes: [(inout TurnSelection) -> Void] = [
                { $0.messageOnly = true }, { $0.selectedOnly = true },
                { $0.lookup = true; $0.subagents = true }, { $0.subagents = false },
                { $0.sharedSubagentInput = SharedSubagentInput("Old") }, { $0.reference = UUID() },
                { $0.revision += 1 }, { $0.credentialRevision = nil }, { $0.record = UUID() }
            ]
            for change in changes {
                var previous = target.initialSelection(7)
                change(&previous)
                #expect(ChatTeamChoice(target: target, previous: previous, chat: peer.chat, options: options) == nil)
            }
            var protection = ComparisonDraftGuard()
            protection.protect()
            for text in ["Check this.\nI1: only one", "Pasted whole draft."] {
                let action = try request(peer, text: text, protection: protection)
                guard case .unavailable = action.review(chat: peer.chat, options: options) else {
                    Issue.record("Protected or incomplete pair fell back to full sharing")
                    return
                }
            }
            #expect(peer.bodies.isEmpty && peer.workspace.turnSelections[peer.chat.id] == nil)
        }
    }

    @Test(arguments: [false, true])
    func continuingTeamCannotFallBackOrRepeatADeliveredRequest(_ lostReceipt: Bool) async throws {
        try await isolated { peer in
            let workspace = peer.workspace, chat = peer.chat
            let action = try request(peer, text: "Check the details of both offers.")
            guard case .shared(let review) = action.review(chat: chat, options: teamOptions()) else {
                Issue.record("Missing full-message review")
                return
            }
            peer.outcome = lostReceipt ? .lostReceipt : .unsupported
            #expect(await !peer.sendShared(review))
            let sent = try #require(peer.submissions.first)
            #expect(sent.selection.sharedSubagentInput?.continuing == true)
            #expect(workspace.turnSelections[chat.id] == nil)
            if lostReceipt {
                let pending = try #require(workspace.pendingSubmission(in: chat.id))
                #expect(pending.request == sent.requestID && pending.receipt == nil)
                peer.outcome = .ok
                // Reconcile against the original host without a second POST.
                try #require(await peer.sendShared(review))
                #expect(workspace.state.chats.first?.messages.last?.text == action.original)
                #expect(await !peer.sendShared(review))
            } else {
                #expect(workspace.error == ChatSharedSubagentReview.unsupported)
                #expect(peer.state.chats.first?.messages.isEmpty == true)
            }
            #expect(workspace.pendingSubmission(in: chat.id) == nil)
            #expect(peer.messagePaths == ["/api/v1/chats/\(chat.id.uuidString)/shared-checks"])
        }
    }

    @Test func continuingTeamCannotMoveToAnotherChatModelOrRenewedAccount() async throws {
        try await isolated { peer in
            let workspace = peer.workspace, chat = peer.chat
            let action = try request(peer, text: "Compare ticket terms.")
            guard case .shared(let review) = action.review(chat: chat, options: teamOptions()) else {
                Issue.record("Missing full-message review")
                return
            }
            let alternate = try #require(peer.state.chatModels.first { $0.id != peer.model.id })
            workspace.state.chats[0].modelID = alternate.id
            #expect(await !peer.sendShared(review))
            workspace.state = peer.state
            let updated = CloudPreviewData.save(.chatGPTSubscription, to: &workspace.state)
            let old = review.target.route
            let current = try #require(ChatModelRoute(peer.model, in: workspace.state))
            #expect(updated == old.connectionID && current.modelID == old.modelID)
            #expect(current.credentialRevision != old.credentialRevision)
            workspace.chatRoutesSeen[chat.id] = current
            #expect(await !peer.sendShared(review))
            #expect(workspace.turnSelections[chat.id] == nil && peer.bodies.isEmpty)
        }
    }

    @Test func continuingTeamKeepsSplitReviewAndWithheldCopiesSeparate() async throws {
        try await isolated { peer in
            let text = "Check costs.\nMemo Larch097.\nI1: Walnut 800\nI2: Cherry 730"
            var protection = ComparisonDraftGuard()
            protection.protect()
            let action = try request(peer, text: text, protection: protection)
            guard case .comparison(let review) = action.review(chat: peer.chat, options: teamOptions()) else {
                Issue.record("Expected isolated material selection")
                return
            }
            var draft = review.draft
            #expect(ChatComparisonGrant(review, edited: draft) == nil)
            try #require(draft.choices.count == 2)
            draft.choices = [.firstAndMain, .withheld]
            let grant = try #require(ChatComparisonGrant(review, edited: draft))
            #expect(peer.bodies.isEmpty && peer.workspace.turnSelections[peer.chat.id] == nil)
            try #require(await peer.send(grant))
            let submitted = try #require(peer.submissions.first)
            #expect(submitted.selection.sharedSubagentInput == nil && submitted.selection.delivery == grant.delivery)
            #expect(peer.bodies.allSatisfy { !$0.contains("Larch097") })
            #expect(peer.messagePaths == ["/api/v1/chats/\(peer.chat.id.uuidString)/comparison-v2"])
        }
    }
}

@MainActor
struct ChatContinuingProgressTests {
    private let now = Date(timeIntervalSince1970: 60_000)

    private func example() -> [SubagentProgress] {
        var first = SubagentProgress(id: UUID(), ordinal: 1, local: false,
            source: .document, sourceOrdinal: 2, continuing: true)
        first.start(at: now)
        first.account(modelCalls: 1, inputTokens: nil, outputTokens: nil)
        first.finish(.cancelled, at: now.addingTimeInterval(2), sentToCloud: true)
        var second = SubagentProgress(id: UUID(), ordinal: 2, local: false,
            source: .document, sourceOrdinal: 1, continuing: true)
        for _ in 0..<3 {
            second.start(at: now)
            second.finish(.completed, at: now.addingTimeInterval(3))
            second.followUp()
        }
        second.start(at: now)
        second.account(modelCalls: 5, inputTokens: 16032, outputTokens: 400)
        second.finish(.completed, at: now.addingTimeInterval(7))
        return [first, second]
    }

    @Test func usageFollowsWorkerAcrossRoundsAndHistoryWithNoInferredCounts() throws {
        let old = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .message)
        #expect(ChatSubagentProgress.usage(old) == nil)
        let values = example()
        let saved = try AppJSON.encoder().encode(values)
        let restored = try AppJSON.decoder().decode([SubagentProgress].self, from: saved)
        try #require(restored == values && SubagentProgress.valid(restored, status: .completed))
        #expect(restored[1].round == 4 && restored[1].sourceOrdinal == 1)
        #expect(ChatSubagentProgress.stopNotice(restored[0]) != nil)
        #expect(ChatSubagentProgress.stopNotice(restored[1]) == nil)
        var invalid = restored
        invalid[0].account(modelCalls: -1, inputTokens: nil, outputTokens: nil)
        #expect(!SubagentProgress.valid(invalid, status: .completed))
        let suite = "synthetic.chat.team." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        try DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language
                let stopped = try #require(ChatSubagentProgress.usage(restored[0]))
                #expect(stopped.contains("1") && !stopped.contains("0"))
                #expect(stopped.contains(language == .english ? "unknown" : "未知"))
                let completed = try #require(ChatSubagentProgress.usage(restored[1]))
                #expect(completed.contains("16032") && completed.contains("400") && completed.contains("5"))
                let billing = language == .english ? "Actual charges" : "实际费用"
                #expect(completed.contains(billing) && stopped.contains(billing))
                var waiting = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .message, continuing: true)
                #expect(ChatSubagentProgress.usage(waiting)?.contains(billing) == false)
                waiting = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .message, continuing: true)
                waiting.account(modelCalls: 1, inputTokens: 123, outputTokens: 14)
                #expect(ChatSubagentProgress.usage(waiting)?.contains(billing) == false)
                let type = DesktopTypography(ui: DesktopTypography.uiRange.upperBound)
                let body = ChatSubagentProgress(agents: restored, cancel: nil)
                    .environment(\.desktopTypography, type)
                let narrow = try #require(ImageRenderer(content: body.frame(width: 240)).cgImage)
                let wide = try #require(ImageRenderer(content: body.frame(width: 600)).cgImage)
                #expect(narrow.height > wide.height && wide.height > 100)
            }
        }
    }

    @Test func anEarlierRoundCanNoLongerBeStoppedAfterRecovery() throws {
        var worker = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .tasks, continuing: true)
        let taskID = UUID(), attempt = UUID(), chat = UUID(), origin = UUID(), workspace = UUID()
        var task = RunSummary(title: "Reply", chatID: chat, now: now, id: taskID, inputMessageID: origin)
        task.status = .running
        task.followUpAttemptID = attempt
        func event(_ sequence: Int, _ worker: SubagentProgress) -> TaskProgress {
            var result = TaskProgress(workspaceID: workspace, taskID: taskID, chatID: chat,
                originMessageID: origin, attemptID: attempt, sequence: sequence, status: .running,
                phase: .searching, verified: 0, missing: 0, date: now)
            result.subagents = [worker]
            return result
        }
        worker.start(at: now)
        let initial = worker
        let shown = event(1, initial)
        for _ in 0..<4 { worker.continueReading(); worker.start(at: now) }
        worker.account(modelCalls: 5, inputTokens: 6789, outputTokens: nil)
        let latest = event(9, worker)
        #expect(latest.cancellation(of: initial, displayed: shown, task: task, workspace: workspace) == nil)
        let current = try #require(latest.cancellation(of: worker, displayed: latest, task: task, workspace: workspace))
        #expect(current.round == 5 && current.attemptID == attempt)
        task.followUpAttemptID = UUID()
        #expect(latest.cancellation(of: worker, displayed: latest, task: task, workspace: workspace) == nil)
    }

    static func progressSample() -> some View {
        let agents = ChatContinuingProgressTests().example()
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: ChatSubagentProgress.summary(agents))
            ChatSubagentProgress(agents: agents, cancel: nil)
        }
    }
}
#endif
