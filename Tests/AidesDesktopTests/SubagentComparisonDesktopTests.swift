#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Client-side contract tests use the real desktop encoder and a private,
/// in-process URLProtocol. The synthetic host only returns a receipt.
@MainActor @Suite(.serialized)
struct SubagentComparisonDesktopTests {
    // A generated UUID can contain a short decimal price. Compare every
    // field with the independently constructed, metadata-only envelope.
    private func checkCreation(_ opening: String, chat: Chat) throws {
        let expected = ChatRequest(id: chat.id, title: L10n.text("New Chat"),
                                   projectID: chat.projectID, areaID: chat.areaID, automaticallyTitle: false)
        let actual = try #require(JSONSerialization.jsonObject(with: Data(opening.utf8)) as? NSDictionary)
        let metadata = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(expected)) as? NSDictionary)
        #expect(actual == metadata)
    }

    private let original = """
    Compare both offers.
    Keep the cap at 520.
    Memo Cedar719.
    I1: 32 seats, total 448.
    I2: 30 seats, total 510.
    """

    func isolated(newChat: Bool = false, local: Bool = false, hostLocal: Bool? = nil, window: Bool = false,
                  archivedProgress: [UUID: UUID]? = nil,
                  _ body: @MainActor (ComparisonDesktopPeer) async throws -> Void) async throws {
        let peer = try ComparisonDesktopPeer(newChat: newChat, local: local)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ComparisonDesktopTransport.self]
        config.urlCache = nil
        let session = URLSession(configuration: config)
        ComparisonDesktopTransport.peers[peer.device] = peer
        defer {
            peer.workspace.stopTestPeer()
            session.invalidateAndCancel()
            if window { ComparisonDesktopTransport.windowDevice = nil }
            ComparisonDesktopTransport.peers[peer.device] = nil
        }
        try await ServerClient.$testSession.withValue(session) {
            let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
            let initial = SyncBootstrap(state: peer.state, cursor: cursor, progress: [], archivedProgress: archivedProgress)
            if window {
                try #require(ComparisonDesktopTransport.windowDevice == nil)
                ComparisonDesktopTransport.windowDevice = peer.device
                // SwiftUI can start a task outside the task-local scope. The
                // loopback fixture keeps this in-memory protocol on the client.
                let client = try ServerClient(endpoint: ServerEndpoint(ComparisonDesktopTransport.windowURL),
                    credential: .init(token: "synthetic", deviceID: peer.device))
                try peer.workspace.activateLoopbackPeer(initial, using: client, local: hostLocal ?? local)
            } else {
                try peer.workspace.activateTestPeer(initial, device: peer.device, local: hostLocal ?? local)
            }
            peer.workspace.files.stop()
            try await body(peer)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func sharedMessageKeepsTheReviewedModel(_ here: Bool, local: Bool) async throws {
        for text in ["只在这台 Mac 上处理。请核实两项金额。", "Process this only on this Mac. Check these totals.",
                     "不上传云端。核实两项金额。", "Do not send this to the cloud. Compare the dates.",
                     "把「只在本机」四字翻译成英文。", "Check these totals."] {
            try await isolated(local: local, hostLocal: here) { peer in
                let review = try #require(try peer.prepareShared(text))
                #expect(review.localHost == here && peer.bodies.isEmpty)
                #expect(await !peer.sendShared(review, text: text + " Changed."))
                #expect(peer.bodies.isEmpty && peer.probes.isEmpty)
                try #require(await peer.sendShared(review))
                let input = try #require(peer.submissions.first)
                #expect(peer.bodies.count == 1 && input.text.utf8.elementsEqual(text.utf8))
                #expect(input.expectedRoute == review.target.route && input.approveCloud == !local)
                #expect(input.expectedRoute.kind == (local ? .mlx : .chatGPT))
                #expect(input.selection.sharedSubagentInput?.matches(text) == true)
            }
        }
    }

    private func approved(_ review: ChatComparisonReview) throws -> ChatComparisonGrant {
        var edited = review.draft
        #expect(ChatComparisonGrant(review, edited: edited) == nil)
        try #require(edited.slots.count == 3)
        edited.choices = [.main, .checksAndMain, .withheld]
        return try #require(ChatComparisonGrant(review, edited: edited))
    }

    @Test(arguments: [false, true])
    func sendsOnlyTheReviewedProjection(_ newChat: Bool) async throws {
        try await isolated(newChat: newChat) { peer in
            let review = try peer.review(original)
            let grant = try approved(review)
            #expect(grant.matchesOriginal(original) && grant.hasWithheld)
            #expect(!grant.matchesOriginal(original + "\nChange the budget."))
            #expect(!grant.text.contains("Cedar719"))
            #expect(!grant.delivery.question(for: .planning).contains("520"))
            for role in [ComparisonDelivery.Role.first, .second] {
                let text = grant.delivery.question(for: role)
                #expect(text.contains("520") && !text.contains("Cedar719") && !text.contains("Compare both offers."))
                #expect(text.contains("448") == (role == .first))
                #expect(text.contains("510") == (role == .second))
            }
            if newChat {
                let creation = ChatRequest.opening(grant.text, in: peer.chat, id: peer.chat.id,
                    selection: peer.workspace.turnSelections[peer.chat.id], attached: false)
                let created = await peer.workspace.createChat(creation)
                try #require(created == peer.chat.id)
                let opening = try #require(peer.opening)
                try checkCreation(opening, chat: peer.chat)
                #expect(!creation.automaticallyTitle)
            }
            let sent = await peer.send(grant, first: newChat)
            try #require(sent)
            let input = try #require(peer.submissions.first)
            #expect(peer.submissions.count == 1 && input.expectedRoute == review.target.route)
            #expect(input.selection.delivery == grant.delivery && input.selection.revision == 7)
            #expect(input.approveCloud && input.selection.subagents == true && input.selection.lookup)
            #expect(input.text.utf8.elementsEqual(grant.delivery.question(for: .answer).utf8))
            let recorded = try #require(peer.workspace.state.chats.first)
            #expect(recorded.messages.last?.text == grant.text && !recorded.title.contains("Cedar719"))
            #expect(peer.workspace.turnSelections[peer.chat.id] == nil)
            #expect(peer.messagePaths == ["/api/v1/chats/\(peer.chat.id.uuidString)/comparison-v2"])
            #expect(peer.bodies.allSatisfy { !$0.contains("Cedar719") && !$0.contains("originalDigest") })
        }
    }

    @Test func changingMethodRequiresTheHostCapabilityAndKeepsExcludedPartsLocal() async throws {
        try await isolated { peer in
            let originalReview = try peer.review(original)
            var choice = originalReview.draft
            choice.choices = [.main, .checksAndMain, .withheld]
            let automatic = try #require(ChatComparisonGrant(originalReview, edited: choice))
            choice.separateChecks = true
            #expect(ChatComparisonGrant(originalReview, edited: choice) == nil)
            let supported = try peer.review(original, supported: true)
            let requested = try #require(ChatComparisonGrant(supported, edited: choice))
            #expect(requested.text.utf8.elementsEqual(automatic.text.utf8))
            #expect(requested.delivery != automatic.delivery)
            var kept = ComparisonDraftGuard()
            kept.protect()
            kept.remember(requested)
            let restored = kept.copy(original)
            #expect(restored.withheld == [2])
            #expect(kept.copy(original + "!").withheld.isEmpty)
            kept.release()
            kept.restore(restored)
            #expect(await peer.send(requested))
            let input = try #require(peer.submissions.first)
            #expect(input.selection.delivery?.separateChecks == true)
            #expect(peer.bodies.allSatisfy { !$0.contains("Cedar719") && !$0.contains("withheldIndices") })
            let review = try #require(ChatWholeReview(guardID: kept.id, original: original, target: supported.target,
                approval: supported.approval, selection: nil, recipient: supported.recipient, localHost: false,
                previouslyWithheld: kept.copy(original).withheld))
            #expect(review.withheldRanges.map { String(review.displayed[$0]) } == ["Memo Cedar719."])
        }
    }

    @Test func unapprovedReplacementsAndChangedRecipientsCannotSend() async throws {
        try await isolated { peer in
            let review = try peer.review(original)
            let grant = try approved(review)
            var altered = try #require(ComparisonDraft.inline(original.replacingOccurrences(of: "448", with: "744")))
            altered.shareAll()
            #expect(ChatComparisonGrant(review, edited: altered) == nil)
            #expect(await !peer.send(grant, text: original))
            #expect(await !peer.send(grant, text: grant.text + " more"))
            #expect(await !peer.workspace.send(original, in: peer.chat.id, modelID: peer.model.id, approveCloud: true))
            let other = try #require(peer.state.chatModels.first { $0.connectionID == peer.model.connectionID && $0.id != peer.model.id })
            peer.workspace.chatRoutesSeen[peer.chat.id] = ChatModelRoute(other, in: peer.state)
            #expect(await !peer.send(grant))
            peer.workspace.chatRoutesSeen[peer.chat.id] = review.target.route
            peer.workspace.turnSelections[peer.chat.id]?.revision += 1
            #expect(await !peer.send(grant))
            peer.workspace.turnSelections[peer.chat.id]?.delivery = grant.delivery
            #expect(await !peer.send(grant))
            #expect(peer.bodies.isEmpty)
        }
    }

    @Test(arguments: ["仅本机。", "Local processing only.", "不要让主模型看见附记。", "Check the dates."])
    func selectedAudienceDeterminesTheProjection(_ prefix: String) async throws {
        try await isolated { peer in
            let text = prefix + "\n" + original
            let review = try peer.review(text)
            var draft = review.draft
            try #require(draft.slots.first == prefix && draft.choices.allSatisfy { $0 == nil })
            #expect(ChatComparisonGrant(review, edited: draft) == nil)
            draft.withholdAll()
            let withheld = try #require(ChatComparisonGrant(review, edited: draft))
            #expect(withheld.matchesOriginal(text) && withheld.delivery.conditions.isEmpty)
            #expect(!withheld.text.contains(prefix))
            draft.choices[0] = .main
            let main = try #require(ChatComparisonGrant(review, edited: draft))
            #expect(main.text.contains(prefix))
            for role in [ComparisonDelivery.Role.planning, .first, .second] {
                #expect(!main.delivery.question(for: role).contains(prefix))
            }
            #expect(peer.bodies.isEmpty)
            try #require(await peer.send(main))
            let input = try #require(peer.submissions.first)
            #expect(input.approveCloud && input.expectedRoute == review.target.route)
            #expect(input.selection.delivery == main.delivery && input.text.utf8.elementsEqual(main.text.utf8))
            #expect(input.selection.sharedSubagentInput == nil && !input.text.contains("Cedar719"))
        }
    }

    @Test func onlyDraftsThatEnteredComparisonRequireFreshConsent() async throws {
        try await isolated { peer in
            let review = try peer.review(original)
            var guardState = ComparisonDraftGuard()
            let ordinary = review.approval
            #expect(guardState.accepts(ordinary, original: original))
            guardState.protect()
            let marker = guardState.id
            guardState.protect()
            #expect(guardState.id == marker)
            for changed in [original, original + "\nAnother requirement.", "Rewrite", ""] {
                #expect(!guardState.accepts(ordinary, original: changed))
            }
            var scoped = ordinary
            scoped.comparison = try approved(review)
            #expect(guardState.accepts(scoped, original: original))
            #expect(!guardState.accepts(scoped, original: original + " edited"))
            guardState.release()
            #expect(!guardState.accepts(scoped, original: original))
            #expect(guardState.accepts(ordinary, original: "New message"))
            guardState.protect()
            #expect(guardState.id != marker)
            #expect(!guardState.accepts(ordinary, original: original))
            #expect(peer.bodies.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func fullDraftNeedsASeparateReceiptAndUsesOnlyTheMessage(_ newChat: Bool) async throws {
        try await isolated(newChat: newChat) { peer in
            let review = try peer.review(original)
            let workspace = peer.workspace
            let chat = peer.chat.id
            var marker = ComparisonDraftGuard()
            marker.protect()
            @MainActor func whole(_ text: String) -> ChatWholeReview? {
                ChatWholeReview(guardID: marker.id, original: text, target: review.target, approval: review.approval,
                                selection: workspace.turnSelections[chat], recipient: review.recipient, localHost: false)
            }
            // Still marked for subtasks, even if the edited text is no
            // longer recognized as a pair. No implicit direct fallback.
            #expect(whole("Edited draft") == nil)
            workspace.turnSelections[chat]?.subagents = nil
            if newChat { workspace.turnSelections[chat] = nil }
            let pending = try #require(whole(original))
            let oldHost = ContextOptions(revision: 7, items: [])
            #expect(ChatWholeGrant(pending, options: oldHost) == nil)
            let host = ContextOptions(revision: 7, items: [], supportsMessageOnly: true)
            let grant = try #require(ChatWholeGrant(pending, options: host))
            #expect(!marker.accepts(review.approval, original: original))
            var seen = review.approval
            seen.whole = grant
            #expect(marker.accepts(seen, original: original))
            #expect(!marker.accepts(seen, original: original + "\n"))
            for prefix in ["仅本机。", "Local processing only.", "不要让主模型看见附记。"] {
                let edited = prefix + "\n" + original
                #expect(!marker.accepts(seen, original: edited))
                let fresh = try #require(whole(edited))
                var confirmed = review.approval
                let freshGrant = try #require(ChatWholeGrant(fresh, options: host))
                confirmed.whole = freshGrant
                #expect(marker.accepts(confirmed, original: edited))
                #expect(!marker.accepts(confirmed, original: original))
            }
            var restored = marker
            restored.release()
            restored.protect()
            #expect(!restored.accepts(seen, original: original))
            #expect(peer.bodies.isEmpty)
            if newChat {
                let request = ChatRequest.opening(original, in: peer.chat, id: chat,
                                                  selection: grant.choice, attached: false)
                #expect(!request.automaticallyTitle)
                let created = await workspace.createChat(request)
                try #require(created == chat)
                let opening = try #require(peer.opening)
                try checkCreation(opening, chat: peer.chat)
            }
            let prior = peer.messagePaths.count
            func send(_ text: String, _ approval: ChatSubmissionApproval) async -> Bool {
                await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: true,
                                     draftID: newChat ? chat : nil, approval: approval)
            }
            #expect(await !send(original + " changed", seen))
            #expect(await !workspace.send(original, in: chat, modelID: peer.model.id, approveCloud: false,
                                          draftID: newChat ? chat : nil, approval: seen))
            let otherHost = try #require(ChatWholeReview(guardID: marker.id, original: original, target: review.target,
                approval: review.approval, selection: workspace.turnSelections[chat], recipient: review.recipient,
                localHost: true))
            var oldLocation = review.approval
            let otherHostGrant = try #require(ChatWholeGrant(otherHost, options: host))
            oldLocation.whole = otherHostGrant
            #expect(await !send(original, oldLocation))
            let other = try #require(peer.state.chatModels.first { $0.connectionID == peer.model.connectionID && $0.id != peer.model.id })
            workspace.chatRoutesSeen[chat] = ChatModelRoute(other, in: peer.state)
            #expect(await !send(original, seen))
            workspace.chatRoutesSeen[chat] = review.target.route
            let selection = workspace.turnSelections[chat]
            workspace.turnSelections[chat] = TurnSelection(revision: 10)
            #expect(await !send(original, seen))
            workspace.turnSelections[chat] = selection
            #expect(peer.messagePaths.count == prior)
            peer.acceptWhole = true
            let sent = await send(original, seen)
            try #require(sent)
            #expect(peer.messagePaths == ["/api/v1/chats/\(chat.uuidString)/message-only"])
            let input = try #require(peer.submissions.first)
            #expect(input.text == original && input.selection.messageOnly == true)
            #expect(input.selection.compatibleWithMessageOnly && input.selection.delivery == nil)
            #expect(input.selection.subagents != true && !input.selection.lookup)
            #expect(workspace.state.chats.first?.messages.last?.text == original)
        }
    }

    @Test(arguments: ["Keep this private.", "Compare the totals."])
    func duplicateCopyRequiresFreshConsentBeforeAnyProbe(_ prefix: String) async throws {
        try await isolated { peer in
            peer.outcome = .unsupported
            let text = prefix + "\nP721.\nI1: cost 448, code P721\nI2: total 510."
            let review = try peer.review(text)
            var edited = review.draft
            edited.withholdAll()
            try #require(edited.requiresCopyReview && !edited.copiesApproved)
            #expect(ChatComparisonGrant(review, edited: edited) == nil)
            edited.setCopiesApproved(true)
            let grant = try #require(ChatComparisonGrant(review, edited: edited))
            #expect(grant.delivery.conditions.isEmpty && !grant.text.contains(prefix))
            #expect(grant.delivery.question(for: .first).contains("P721"))
            #expect(!grant.delivery.question(for: .second).contains("P721"))
            edited.choices[0] = .main
            #expect(!edited.copiesApproved && edited.requiresCopyReview)
            #expect(ChatComparisonGrant(review, edited: edited) == nil)
            edited.shareAll()
            #expect(!edited.requiresCopyReview)
            #expect(ChatComparisonGrant(review, edited: edited) != nil)
            #expect(peer.probes.isEmpty && peer.bodies.isEmpty && peer.submissions.isEmpty)
        }
    }

    @Test(arguments: [0, 1, 2, 3, 4, 5], [false, true])
    func copyAwareHostIsRequiredEvenAfterAnEarlierReview(_ host: Int, _ separate: Bool) async throws {
        try await isolated { peer in
            var options = ContextOptions(revision: 7, items: [], supportsMessageOnly: true)
            options.comparisonVersion = host == 0 ? nil : host
            options.subagentVersion = 1
            options.sharedSubagentVersion = 1
            options.supportsSeparateChecks = separate
            #expect(!ChatComparisonReview.supported(by: nil))
            #expect(ChatComparisonReview.supported(by: options) == (host == 4))
            #expect(ChatComparisonReview.supported(by: options, separate: true) == (host == 4 && separate))
            let snapshot = try peer.review(original)
            let grant = try approved(snapshot)
            #expect(grant.delivery.version == 4)
            options.comparisonVersion = 2
            #expect(!ChatComparisonReview.supported(by: options, separate: snapshot.supportsSeparateChecks))
            #expect(peer.bodies.isEmpty && peer.probes.isEmpty)
        }
    }

    @Test func missingRouteNeverFallsBack() async throws {
        try await isolated { peer in
            let grant = try approved(peer.review(original))
            peer.outcome = .unsupported
            #expect(await !peer.send(grant))
            #expect(peer.workspace.turnSelections[peer.chat.id]?.subagents == true)
            #expect(peer.workspace.error == ChatComparisonReview.unsupported)
            let sent = try #require(peer.submissions.first)
            #expect(sent.text.utf8.elementsEqual(grant.text.utf8))
            #expect(sent.selection.delivery == grant.delivery)
            #expect(peer.bodies.count == 1 && !peer.bodies[0].contains("Cedar719"))
            #expect(peer.bodies.allSatisfy { !$0.contains("withheldIndices") && !$0.contains("originalDigest") })
            #expect(peer.messagePaths == ["/api/v1/chats/\(peer.chat.id.uuidString)/comparison-v2"])
        }
    }

    @Test(arguments: [false, true])
    func unresolvedComparisonKeepsItsIdentityAcrossExplicitRetry(_ timeout: Bool) async throws {
        try await isolated { peer in
            let review = try peer.review(original)
            let grant = try approved(review)
            peer.outcome = timeout ? .timeout : .drop
            #expect(await !peer.send(grant))
            try #require(peer.workspace.pendingComparison(in: peer.chat.id))
            var different = review.draft
            different.shareAll()
            let changed = try #require(ChatComparisonGrant(review, edited: different))
            #expect(await !peer.send(changed))
            #expect(peer.submissions.count == 1)
            peer.outcome = .ok
            #expect(await peer.send(grant))
            #expect(peer.submissions.count == 2 && Set(peer.submissions.map(\.requestID)).count == 1)
            #expect(Set(peer.messagePaths).count == 1 && peer.state.chats.first?.messages.count == 1)
        }
    }

    @Test func lateReceiptBelongsOnlyToItsOriginalDraftAndSelection() async throws {
        try await isolated { peer in
            let grant = try approved(peer.review(original))
            peer.outcome = .lostReceipt
            #expect(await !peer.send(grant))
            let workspace = peer.workspace
            let chat = peer.chat.id
            let pending = try #require(workspace.pendingSubmission(in: chat))
            #expect(pending.receipt == nil)
            let replacement = TurnSelection(revision: 29)
            workspace.turnSelections[chat] = replacement
            workspace.state = peer.state
            #expect(workspace.retainedComparison(in: chat, request: pending.request, matches: original))
            #expect(!workspace.retainedComparison(in: chat, request: pending.request, matches: "replacement"))
            #expect(!workspace.retainedComparison(in: chat, request: UUID(), matches: original))
            #expect(workspace.dismissSubmission(in: chat, request: pending.request))
            #expect(ChatReviewBaseline(replacement).matches(workspace.turnSelections[chat]))
            #expect(peer.submissions.count == 1)
        }
    }
}

@MainActor final class ComparisonDesktopPeer {
    enum Outcome { case ok, unsupported, drop, lostReceipt, timeout }
    struct Submission: Decodable {
        let requestID: UUID
        let text: String
        let expectedRoute: ChatModelRoute
        let approveCloud: Bool
        let selection: TurnSelection
    }

    let workspace = Workspace()
    let device = UUID()
    let chat: Chat
    let model: ModelProfile
    var state: AppState
    var outcome = Outcome.ok
    var acceptWhole = false
    var acceptShared = false
    var acceptPlain = false
    var localSoloPath: String?
    var legacyOptions: ContextOptions?
    var probes = [Data]()
    var submissions = [Submission]()
    var opening: String?
    var messagePaths = [String]()
    var restoredProgress: TaskProgressPage?
    var progressRequests = [String]()
    var bodies = [String]()

    init(newChat: Bool, local: Bool) throws {
        var initial = AppState()
        initial.inputPolicyVersion = AppState.currentInputPolicy
        let profile: ModelProfile
        if local {
            profile = ModelProfile(name: "Synthetic local", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
            initial.models.append(profile)
        } else {
            let connection = CloudPreviewData.save(.chatGPTSubscription, to: &initial)
            let enabled = initial.enableCloudConnection(connection)
            try #require(enabled)
            profile = try #require(initial.chatModels.first { $0.connectionID == connection })
        }
        var room = Chat(title: "Comparison", role: .task)
        room.modelID = profile.id
        initial.chats = newChat ? [] : [room]
        chat = room
        state = initial
        model = profile
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
    }

    func review(_ original: String, supported: Bool = false, separate: Bool = false) throws -> ChatComparisonReview {
        var draft = try #require(ComparisonDraft.inline(original))
        draft.separateChecks = separate
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        var selection = target.initialSelection(7)
        selection.lookup = true
        selection.subagents = true
        workspace.turnSelections[chat.id] = selection
        workspace.chatRoutesSeen[chat.id] = target.route
        return ChatComparisonReview(draft: draft, target: target, approval: workspace.submissionApproval(for: chat),
            recipient: model.name + "\n" + state.billingLabel(for: model), supportsSeparateChecks: supported,
            selection: ChatReviewBaseline(selection),
            originalDigest: ChatComparisonReview.digest(original), localHost: workspace.isLocalMode)
    }

    func send(_ grant: ChatComparisonGrant, text: String? = nil, first: Bool = false) async -> Bool {
        var approval = workspace.submissionApproval(for: chat)
        approval.comparison = grant
        return await workspace.send(text ?? grant.text, in: chat.id, modelID: model.id,
                                    approveCloud: !model.kind.isLocal, draftID: first ? chat.id : nil, approval: approval)
    }

    func prepareShared(_ text: String, version: Int? = 1, documents: [UUID] = [],
                       guardState: ComparisonDraftGuard = .init(),
                       hostLocal: Bool? = nil) throws -> ChatSharedSubagentReview? {
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        let items = documents.map { TurnOption($0, .reference, "Brief", "Synthetic", eligible: true) }
        var options = ContextOptions(revision: 7, items: items)
        options.subagentVersion = 1
        options.sharedSubagentVersion = version
        var selection = target.initialSelection(7)
        selection.lookup = true
        selection.subagents = true
        selection.documents = documents
        selection.approved = documents
        workspace.turnSelections[chat.id] = selection
        workspace.chatRoutesSeen[chat.id] = target.route
        return ChatSharedSubagentReview(original: text, target: target, approval: workspace.submissionApproval(for: chat),
            selection: selection, options: options,
            recipient: model.name + "\n" + state.billingLabel(for: model),
            localHost: hostLocal ?? workspace.isLocalMode, protection: guardState)
    }

    func sendShared(_ review: ChatSharedSubagentReview, text: String? = nil, first: Bool = false) async -> Bool {
        var approval = review.approval
        approval.shared = ChatSharedSubagentGrant(review)
        acceptShared = true
        return await workspace.send(text ?? review.original.trimmed, in: chat.id, modelID: model.id,
                                    approveCloud: !model.kind.isLocal, draftID: first ? chat.id : nil, approval: approval)
    }

    func receive(_ path: String, _ body: Data) throws -> Int {
        let wire = String(decoding: body, as: UTF8.self)
        bodies.append(wire)
        if path == "/api/v1/chats" {
            opening = wire
            state.chats.append(chat)
        } else {
            messagePaths.append(path)
            if let localSoloPath {
                guard path == "/api/v1/chats/\(chat.id.uuidString)/\(localSoloPath)" else { return 404 }
                let payload = try desktopMessagePayload(body, action: localSoloPath)
                guard outcome != .unsupported else { return 404 }
                let fields = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
                #expect(fields["selection"] == nil && fields["approveCloud"] as? Bool == false)
                let text = try #require(fields["text"] as? String)
                let request = try #require((fields["requestID"] as? String).flatMap(UUID.init(uuidString:)))
                let id = ChatSubmission.messageID(device: device, chat: chat.id, request: request)
                guard let row = state.chats.firstIndex(where: { $0.id == chat.id }) else { return 409 }
                state.chats[row].messages.append(Message(text, role: .user, id: id))
                state.revision += 1
                return 200
            }
            let action = acceptWhole ? "message-only" : acceptShared ? "shared-checks" : acceptPlain ? "messages" : "comparison-v2"
            guard path == "/api/v1/chats/\(chat.id.uuidString)/\(action)" else { return 404 }
            let payload = try desktopMessagePayload(body, action: action)
            let input = try AppJSON.decoder().decode(Submission.self, from: payload)
            submissions.append(input)
            if outcome == .unsupported { return 404 }
            if outcome == .timeout { return 408 }
            if outcome == .drop { throw URLError(.notConnectedToInternet) }
            let id = ChatSubmission.messageID(device: device, chat: chat.id, request: input.requestID)
            guard let row = state.chats.firstIndex(where: { $0.id == chat.id }) else { return 409 }
            state.chats[row].messages.append(Message(input.text, role: .user, id: id))
        }
        state.revision += 1
        if outcome == .lostReceipt { throw URLError(.networkConnectionLost) }
        return 200
    }
}

private final class ComparisonDesktopTransport: URLProtocol, @unchecked Sendable {
    static let windowURL = "https://127.0.0.1:52068"
    @MainActor static var windowDevice: UUID?
    @MainActor static var peers = [UUID: ComparisonDesktopPeer]()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private struct Reply: Sendable {
        let owner: ComparisonDesktopTransport
        @MainActor func run() {
            do { try owner.deliver() }
            catch { owner.client?.urlProtocol(owner, didFailWithError: error) }
        }
    }

    override func startLoading() {
        let reply = Reply(owner: self)
        Task { @MainActor in reply.run() }
    }

    @MainActor private func deliver() throws {
        guard let url = request.url, let host = url.host else { throw ServerError.invalidAddress }
        let peer: ComparisonDesktopPeer
        if url.absoluteString.hasPrefix(Self.windowURL + "/api/v1/"),
           let id = Self.windowDevice, let window = Self.peers[id] {
            peer = window
        } else {
            guard host.hasSuffix(".example.invalid"), let id = UUID(uuidString: String(host.prefix(36))),
                  let match = Self.peers[id] else { throw ServerError.invalidAddress }
            peer = match
        }
        let status: Int
        var progressData: Data?
        if request.httpMethod == "POST", url.path.hasPrefix("/api/v1/chats") || url.path.hasPrefix("/api/v1/threads") {
            status = try peer.receive(url.path, body())
        } else if url.path.hasPrefix("/api/v1/tasks/"), url.path.hasSuffix("/progress") {
            peer.progressRequests.append("\(request.httpMethod ?? "") \(url.path)?\(url.query ?? "")")
            guard let page = peer.restoredProgress else { return }
            guard let summary = page.summary, request.httpMethod == "GET",
                  url.path == "/api/v1/tasks/\(summary.taskID.uuidString)/progress",
                  url.query == "after=0", peer.progressRequests.count == 1 else {
                throw ServerError.invalidResponse
            }
            progressData = try AppJSON.encoder().encode(page)
            status = 200
        } else if url.path == "/api/v1/context/options" {
            peer.probes.append(try body())
            status = peer.legacyOptions == nil ? 404 : 200
        } else if url.path == "/api/v1/state" {
            if peer.outcome == .lostReceipt { throw URLError(.notConnectedToInternet) }
            status = 200
        } else { return } // Unrelated subscription polls remain pending until teardown.
        let data: Data
        if let progressData {
            data = progressData
        } else if url.path == "/api/v1/context/options", let options = peer.legacyOptions {
            data = try AppJSON.encoder().encode(options)
        } else {
            data = try status == 200 ? AppJSON.encoder().encode(peer.state) : AppJSON.encoder().encode(["reason":"Unknown route"])
        }
        guard let reply = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { throw ServerError.invalidResponse }
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while result.count < 64 * 1024 {
            let n = stream.read(&bytes, maxLength: 1024)
            if n == 0 { return result }
            guard n > 0 else { throw ServerError.invalidResponse }
            result.append(contentsOf: bytes.prefix(n))
        }
        throw ServerError.invalidResponse
    }
}

extension SubagentComparisonDesktopTests {
    @Test(arguments: [false, true], [false, true])
    func sharedChecksUseAReviewBoundToTheExactQuestionAndSelectedDocuments(_ local: Bool, _ first: Bool) async throws {
        try await isolated(newChat: first, local: local) { peer in
            let text = "  Find the launch date in the approved material for Cedar85. \n"
            let docs = [UUID(), UUID()]
            let review = try #require(try peer.prepareShared(text, documents: docs))
            let workspace = peer.workspace
            let id = peer.chat.id
            let menu = try #require(workspace.turnSelections[id])
            #expect(menu.sharedSubagentInput == nil && peer.bodies.isEmpty)
            if first {
                let creation = ChatRequest.opening(text, in: peer.chat, id: id, selection: menu, attached: false)
                #expect(!creation.automaticallyTitle)
                let created = await workspace.createChat(creation)
                try #require(created == id)
                let wire = try #require(peer.opening)
                #expect(!wire.contains("Cedar85") && !wire.contains("sharedSubagentInput"))
            }
            #expect(await !workspace.send(text.trimmed, in: id, modelID: peer.model.id, approveCloud: !local))
            #expect(await !peer.sendShared(review, text: text.trimmed + " Edited.", first: first))
            workspace.chatRoutesSeen[id] = nil
            #expect(await !peer.sendShared(review, first: first))
            workspace.chatRoutesSeen[id] = review.target.route
            let other = Chat(title: "Another", role: .task)
            workspace.state.chats.append(other)
            var switched = review.approval
            switched.shared = ChatSharedSubagentGrant(review)
            #expect(await !workspace.send(text.trimmed, in: other.id, modelID: peer.model.id,
                                          approveCloud: !local, draftID: id, approval: switched))
            workspace.state.chats.removeLast()
            workspace.turnSelections[id]?.approved = [docs[0]]
            #expect(await !peer.sendShared(review, first: first))
            workspace.turnSelections[id] = menu
            workspace.turnSelections[id]?.sharedSubagentInput = SharedSubagentInput(text.trimmed)
            #expect(await !peer.sendShared(review, first: first))
            workspace.turnSelections[id] = menu
            #expect(peer.messagePaths.isEmpty)
            try #require(await peer.sendShared(review, first: first))
            let input = try #require(peer.submissions.first)
            #expect(input.text.utf8.elementsEqual(text.trimmed.utf8))
            #expect(input.selection.sharedSubagentInput?.matches(input.text) == true)
            #expect(input.selection.sharedSubagentInput?.matches(input.text + " more") == false)
            #expect(input.selection.subagents == true && input.selection.lookup && input.selection.delivery == nil)
            #expect(input.selection.approved == docs && input.selection.documents == docs)
            #expect(input.expectedRoute == review.target.route && input.approveCloud == !local)
            #expect(peer.messagePaths == ["/api/v1/chats/\(id.uuidString)/shared-checks"])
            #expect(ChatRoutes.threads.path(.shared, in: id) == ["threads", id.uuidString, "shared-checks"])
            #expect(workspace.turnSelections[id] == nil)
            #expect(await !peer.sendShared(review))
            #expect(peer.messagePaths.count == 1)
        }
    }

    @Test(arguments: [false, true])
    func onlyAnUnmarkedUnprotectedDraftOnTheReviewedHostCanBeShared(_ local: Bool) async throws {
        try await isolated(local: local) { peer in
            let question = "Check the order total."
            for version in [nil, 0, 2] as [Int?] {
                let unsupported = try peer.prepareShared(question, version: version)
                #expect(unsupported == nil)
            }
            for text in ["The planner must not receive these prices.", "Only the second reviewer may read this.",
                         "Do not delegate.", "Local processing only. Check the order total.", "仅本机。"] {
                let review = try #require(try peer.prepareShared(text))
                #expect(review.original == text && review.approval.shared == nil)
                #expect(peer.workspace.turnSelections[peer.chat.id]?.sharedSubagentInput == nil)
            }
            let changed = try #require(try peer.prepareShared(question, hostLocal: !local))
            #expect(await !peer.sendShared(changed))
            var guardState = ComparisonDraftGuard()
            let regular = try #require(try peer.prepareShared(question))
            var approval = regular.approval
            approval.shared = ChatSharedSubagentGrant(regular)
            #expect(guardState.accepts(approval, original: question))
            #expect(!guardState.accepts(approval, original: question + " "))
            guardState.restore(.init(text: original, withheld: [2]))
            #expect(!guardState.accepts(approval, original: question))
            let protected = try peer.prepareShared(question, guardState: guardState)
            #expect(protected == nil && peer.bodies.isEmpty)
            #expect(peer.submissions.isEmpty)
        }
    }

    @Test(arguments: ["1. Pine\n2. Cedar", "甲：蓝\n乙：绿", "报价甲：一百\n报价乙：二百",
                      "Quote A: first\nQuote B: second", "Rev 2: first\nRev 3: second",
                      "Use I1: first and I2: second as examples."])
    func ordinaryLabelsNeedIndependentWholeMessageApproval(_ text: String) async throws {
        try await isolated { peer in
            guard case .shared = ChatCheckReview(text) else {
                Issue.record("Ordinary text should allow a whole-message review.")
                return
            }
            #expect(ComparisonDraft.inline(text) == nil)
            let review = try #require(try peer.prepareShared(text))
            #expect(review.approval.shared == nil)
            #expect(peer.workspace.turnSelections[peer.chat.id]?.sharedSubagentInput == nil)
            #expect(await !peer.workspace.send(text, in: peer.chat.id, modelID: peer.model.id, approveCloud: true,
                                              approval: review.approval))
            #expect(peer.probes.isEmpty && peer.bodies.isEmpty)
            try #require(await peer.sendShared(review))
            let sent = try #require(peer.submissions.first)
            #expect(peer.submissions.count == 1 && sent.text.utf8.elementsEqual(text.utf8))
            #expect(sent.selection.sharedSubagentInput?.matches(text) == true && sent.selection.delivery == nil)
        }
    }

    @Test func unmarkedRestoredDraftKeepsItsPreviousProtection() async throws {
        try await isolated { peer in
            let text = "Keep the cap at 520.\nMemo Cedar719.\nQuote A: first\nQuote B: second"
            let oldReview = try #require(try peer.prepareShared(text))
            var approvedEarlier = oldReview.approval
            approvedEarlier.shared = ChatSharedSubagentGrant(oldReview)
            var guardState = ComparisonDraftGuard()
            guardState.restore(.init(text: text, withheld: [1]))
            #expect(!guardState.accepts(approvedEarlier, original: text))
            let shared = try peer.prepareShared(text, guardState: guardState)
            #expect(shared == nil && guardState.copy(text).withheld == [1])
            #expect(!guardState.accepts(peer.workspace.submissionApproval(for: peer.chat), original: text))
            #expect(peer.probes.isEmpty && peer.bodies.isEmpty)
        }
    }

    @Test(arguments: ["I1: first only", "I2: second\nI1: first", "I1: first\nI1: again",
                      "I1: first\nI2: second\nI3: third", "I1: first\nQuote B: second",
                      "I1：\nI2：第二份", "I1：第一份\nI2：", "I1: first\nI3: third"])
    func malformedHeadingsCannotFallBackToWholeMessageSharing(_ headings: String) async throws {
        try await isolated { peer in
            let text = "Please share everything.\n" + headings
            guard case .invalidPair = ChatCheckReview(text) else {
                Issue.record("An incomplete, conflicting or misordered pair needs editing.")
                return
            }
            #expect(ComparisonDraft.inline(text) == nil)
            let review = try peer.prepareShared(text)
            #expect(review == nil)
            #expect(await !peer.workspace.send(text, in: peer.chat.id, modelID: peer.model.id, approveCloud: true))
            #expect(peer.probes.isEmpty && peer.bodies.isEmpty)
        }
    }

    @Test func selectedLocalModelKeepsTwoOriginalsInSeparateProjection() async throws {
        try await isolated(local: true) { peer in
            let localOnly = "仅本机。\n" + original
            let review = try peer.review(localOnly)
            var draft = review.draft
            draft.withholdAll()
            let grant = try #require(ChatComparisonGrant(review, edited: draft))
            try #require(grant.matchesOriginal(localOnly))
            try #require(await peer.send(grant))
            let input = try #require(peer.submissions.first)
            #expect(!input.approveCloud && input.selection.sharedSubagentInput == nil)
            #expect(input.selection.delivery == grant.delivery && !input.text.contains("Cedar719"))
            #expect(peer.messagePaths == ["/api/v1/chats/\(peer.chat.id.uuidString)/comparison-v2"])
        }
    }

    @Test func unrelatedSyncKeepsReviewWhileChangedSourcesRequireReviewAgain() async throws {
        try await isolated { peer in
            let text = "Check the order total."
            let doc = UUID()
            let review = try #require(try peer.prepareShared(text, documents: [doc]))
            let menu = try #require(peer.workspace.turnSelections[peer.chat.id])
            peer.workspace.state.revision += 1
            let target = try #require(ChatTurnTarget(peer.workspace, chat: peer.chat, model: peer.model))
            try #require(target != review.target)
            func options(_ preview: String) -> ContextOptions {
                let item = TurnOption(doc, .reference, "Brief", preview, eligible: true)
                var result = ContextOptions(revision: 7, items: [item])
                result.subagentVersion = 1
                result.sharedSubagentVersion = 1
                return result
            }
            let same = options("Synthetic")
            #expect(review.matches(target: target, original: text, selection: menu, options: same))
            #expect(!review.matches(target: target, original: text + " ", selection: menu, options: same))
            #expect(!review.matches(target: target, original: text, selection: menu, options: options("Updated")))
            var cleared = menu
            cleared.approved = []
            #expect(!review.matches(target: target, original: text, selection: cleared, options: same))
            #expect(peer.bodies.isEmpty)
        }
    }

    @Test(arguments: ["Do not delegate.", "Ask two assistants.", "不要分工。", "请分别核对。"], [false, true])
    func wordingCannotSelectOrAuthorizeAReview(_ instruction: String, _ pair: Bool) async throws {
        try await isolated { peer in
            let text = pair ? instruction + "\nI1：first item\nI2：second item" : instruction
            let shared = try peer.prepareShared(text)
            switch ChatCheckReview(text) {
            case .pair(let draft) where pair:
                #expect(shared == nil)
                #expect(draft.slots == [instruction] && draft.choices == [nil] && draft.delivery == nil)
            case .shared where !pair:
                #expect(shared?.original == text && shared?.approval.shared == nil)
            default:
                Issue.record("Only the declared pair should change the review.")
                return
            }
            let id = peer.chat.id
            let target = try #require(ChatTurnTarget(peer.workspace, chat: peer.chat, model: peer.model))
            var seen = peer.workspace.submissionApproval(for: peer.chat)
            var protected = ComparisonDraftGuard()
            protected.restore(.init(text: text, withheld: pair ? [0] : []))
            #expect(!protected.accepts(seen, original: text))
            let beforeClosing = ChatWholeReview(guardID: protected.id, original: text, target: target, approval: seen,
                selection: peer.workspace.turnSelections[id], recipient: peer.model.name, localHost: false)
            #expect(beforeClosing == nil)
            // Clearing a restored delegation never authorizes the whole draft.
            peer.workspace.turnSelections[id]?.subagents = nil
            #expect(!protected.accepts(seen, original: text))
            let afterClosing = try #require(ChatWholeReview(guardID: protected.id, original: text, target: target,
                approval: seen, selection: peer.workspace.turnSelections[id], recipient: peer.model.name, localHost: false,
                previouslyWithheld: protected.copy(text).withheld))
            #expect(afterClosing.withheldRanges.count == (pair ? 1 : 0))
            #expect(peer.bodies.isEmpty)
            let options = ContextOptions(revision: 7, items: [], supportsMessageOnly: true)
            let afterClosingGrant = try #require(ChatWholeGrant(afterClosing, options: options))
            seen.whole = afterClosingGrant
            #expect(protected.accepts(seen, original: text))
            peer.acceptWhole = true
            try #require(await peer.workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true, approval: seen))
            let sent = try #require(peer.submissions.first)
            #expect(peer.submissions.count == 1 && sent.text.utf8.elementsEqual(text.utf8))
            #expect(sent.selection.messageOnly == true && sent.selection.subagents != true)
            #expect(sent.selection.sharedSubagentInput == nil && sent.selection.delivery == nil)
        }
    }

    @Test func sharedRetryKeepsItsIdentityAndRejectsAnUnsupportedHost() async throws {
        try await isolated { peer in
            let text = "Check the order total."
            let review = try #require(try peer.prepareShared(text))
            let id = peer.chat.id
            peer.outcome = .timeout
            #expect(await !peer.sendShared(review))
            #expect(peer.workspace.pendingComparison(in: id))
            #expect(peer.workspace.turnSelections[id]?.sharedSubagentInput == nil)
            let changed = try #require(try peer.prepareShared(text + " Revised."))
            #expect(await !peer.sendShared(changed))
            #expect(peer.submissions.count == 1)
            let renewed = try #require(try peer.prepareShared(text))
            peer.outcome = .ok
            try #require(await peer.sendShared(renewed))
            #expect(peer.submissions.count == 2 && Set(peer.submissions.map(\.requestID)).count == 1)
            #expect(Set(peer.messagePaths).count == 1)
        }
        try await isolated { peer in
            let review = try #require(try peer.prepareShared("Check the order total."))
            peer.outcome = .unsupported
            #expect(await !peer.sendShared(review))
            #expect(peer.workspace.error == ChatSharedSubagentReview.unsupported)
            #expect(peer.messagePaths == ["/api/v1/chats/\(peer.chat.id.uuidString)/shared-checks"])
            #expect(peer.workspace.turnSelections[peer.chat.id]?.sharedSubagentInput == nil)
        }
    }

    enum LocalCompatibility: CaseIterable { case current, beforeTeams, reviewed, implicit, unknown, missing, downgraded }

    @Test(arguments: LocalCompatibility.allCases)
    func ordinaryLocalWithoutSourcesKeepsItsActualScope(_ host: LocalCompatibility) async throws {
        try await isolated(local: true) { peer in
            let id = peer.chat.id
            let target = try #require(ChatTurnTarget(peer.workspace, chat: peer.chat, model: peer.model))
            peer.workspace.chatRoutesSeen[id] = target.route
            let current = host == .current || host == .downgraded
            peer.workspace.state.supportsLocalSolo = current
            peer.localSoloPath = current ? "local-reply" : "messages"
            if host != .missing {
                var options = ContextOptions(revision: 7, items: [])
                if host == .implicit || host == .reviewed { options.subagentVersion = 1 }
                if host == .reviewed { options.sharedSubagentVersion = 1 }
                if host == .unknown { options.subagentVersion = 2 }
                peer.legacyOptions = options
            }
            if host == .downgraded { peer.outcome = .unsupported }
            let text = "Only use the local model. Explain the earlier note about Glacier493."
            let accepted = await peer.workspace.send(text, in: id, modelID: peer.model.id, approveCloud: false)
            let success = host == .current || host == .beforeTeams || host == .reviewed
            #expect(accepted == success)
            #expect(peer.workspace.turnSelections[id] == nil)
            #expect(peer.probes.count == (current ? 0 : 1))
            for data in peer.probes {
                let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(Set(fields.keys).isSubset(of: ["id", "area", "project"]))
                #expect(!String(decoding: data, as: UTF8.self).contains("Glacier493"))
            }
            let expected = current ? "local-reply" : "messages"
            let paths = current || success ? ["/api/v1/chats/\(id.uuidString)/\(expected)"] : []
            #expect(peer.messagePaths == paths)
            #expect((peer.state.chats.first?.messages.last?.text == text) == success)
            if !current && !success { #expect(peer.bodies.isEmpty) }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func existingLookupVetoesLocalDelegationEvenAfterHostDowngrade(_ local: Bool, _ current: Bool) async throws {
        try await isolated(local: local) { peer in
            let target = try #require(ChatTurnTarget(peer.workspace, chat: peer.chat, model: peer.model))
            var selection = target.initialSelection(7)
            selection.lookup = true
            let id = peer.chat.id
            peer.workspace.turnSelections[id] = selection
            peer.workspace.chatRoutesSeen[id] = target.route
            peer.workspace.state.supportsLocalSolo = current
            let approval = peer.workspace.submissionApproval(for: peer.chat)
            peer.acceptPlain = true
            try #require(await peer.workspace.send("Check the order total.", in: id, modelID: peer.model.id,
                                                   approveCloud: !local, approval: approval))
            let input = try #require(peer.submissions.first)
            if local { selection.subagents = false }
            #expect(ChatReviewBaseline(selection).matches(input.selection))
            #expect(peer.messagePaths == ["/api/v1/chats/\(id.uuidString)/messages"])
        }
    }
}

extension SubagentComparisonDesktopTests {
    /// A native, nonactivating window captures just this test's content.
    /// The only actions are on the real scope choice and confirmation in
    /// that window. There is no global keyboard, mouse or screen access.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_COMPARISON_DESKTOP_PREVIEWS"]?.isEmpty == false))
    func nativeScopeAndExplicitConfirmation() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_COMPARISON_DESKTOP_PREVIEWS"])
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let application = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let name = "synthetic.comparison." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        // SwiftUI may resolve labels outside the localization task.
        let defaults = UserDefaults.standard
        let prior = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(prior, forName: UserDefaults.argumentDomain) }
        let localization = DesktopLocalization(preferences: preferences)
        try await DesktopLocalization.$shared.withValue(localization) {
            for locale in [AppLanguage.simplifiedChinese, .english] {
                var domain = prior
                domain["aides.language"] = locale.rawValue
                defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
                localization.language = locale
                let zh = locale == .simplifiedChinese
                let scheme = zh ? ColorScheme.light : .dark
                let type = DesktopTypography(ui: 19)
                for separate in [false, true] {
                    let prefix = (zh ? "zh-light" : "en-dark") + (separate ? "-separate" : "")
                    try await isolated { peer in
                        let copies = ProcessInfo.processInfo.environment["AIDES_COMPARISON_COPIES"] == "1"
                        var text = zh ? "比较两份报价。\n上限为 520 元。\n备注 Cedar719。\nI1：32 席合计 448 元。\nI2：30 席合计 510 元。" : original
                        if copies {
                            text = zh
                                ? "核对席位。\n上限为 520 元。\n含税价。\nI1：含税价。32 席合计 448 元。\nI2：30 席合计 510 元。"
                                : "Check capacity.\nKeep the cap at 520.\nTax included.\nI1: Tax included. 32 seats total 448.\nI2: 30 seats, total 510."
                        }
                        let review = try peer.review(text, supported: true, separate: separate)
                        var accepted: ChatComparisonGrant?
                        let size = CGSize(width: 368, height: 702)
                        let root = ChatComparisonReviewSheet(review: review, current: true) { accepted = $0 }
                            .frame(width: size.width, height: size.height)
                            .background(DesktopSurface.content(in: scheme))
                            .desktopColors().defaultAppStorage(preferences)
                            .environment(\.desktopTypography, type)
                            .environment(\.colorScheme, scheme)
                            .environment(\.locale, L10n.locale)
                            .font(type.uiFont(.body))
                        let host = NSHostingView(rootView: AnyView(root))
                        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size),
                                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                        panel.isReleasedWhenClosed = false
                        panel.alphaValue = 0
                        panel.ignoresMouseEvents = true
                        panel.appearance = NSAppearance(named: zh ? .aqua : .darkAqua)
                        panel.contentView = host
                        panel.orderBack(nil)
                        defer { panel.close() }

                        @MainActor func node(_ id: String) -> AnyObject? {
                            let application = AXUIElementCreateApplication(getpid())
                            var windows: CFTypeRef?
                            _ = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows)
                            _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 20, y: 20)))
                            var seen = Set<ObjectIdentifier>(), pending: [AnyObject] = [host]
                            while let item = pending.popLast(), seen.count < 1200 {
                                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                                if item.accessibilityIdentifier?() == id { return item }
                                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                            }
                            return nil
                        }

                        @MainActor func settle(_ ready: @MainActor () -> Bool) async throws {
                            for _ in 0..<40 {
                                try await Task.sleep(for: .milliseconds(60))
                                host.layoutSubtreeIfNeeded()
                                if ready() { return }
                            }
                            try #require(ready())
                        }

                        @MainActor func snapshot(_ suffix: String) throws {
                            try #require(host.bounds.size == size)
                            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                            host.cacheDisplay(in: host.bounds, to: bitmap)
                            let data = try #require(bitmap.representation(using: .png, properties: [:]))
                            try data.write(to: folder.appending(path: "\(prefix)-\(suffix).png"), options: .atomic)
                        }

                        try await settle { node("comparison-send-once")?.isAccessibilityEnabled?() == false }
                        try snapshot("before")
                        if ProcessInfo.processInfo.environment["AIDES_COMPARISON_RESELECT"] == "1" {
                            // All interactions target this test's offscreen panel.
                            // No global events or actions in another process.
                            @MainActor func press(_ id: String) async throws {
                                try await settle { node(id)?.isAccessibilityEnabled?() == true }
                                let item = try #require(node(id))
                                try #require(item.accessibilityPerformPress?() == true)
                            }
                            @MainActor func pick(_ index: Int, _ row: Int) async throws {
                                func triggers(_ view: NSView) -> [DesktopPickerTrigger] {
                                    if let item = view as? DesktopPickerTrigger { return [item] }
                                    return view.subviews.flatMap { triggers($0) }
                                }
                                try await settle { triggers(host).count == 4 }
                                let entries = triggers(host).sorted {
                                    let l = $0.convert($0.bounds, to: host).midY
                                    let r = $1.convert($1.bounds, to: host).midY
                                    return host.isFlipped ? l < r : l > r
                                }
                                let picker = entries[index]
                                let old = picker.accessibilityValue() as? String
                                let codes: [UInt16] = [115] + Array(repeating: 125, count: row) + [36]
                                for code in codes {
                                    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                                        characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
                                    picker.keyDown(with: event)
                                    for child in panel.childWindows ?? [] {
                                        child.alphaValue = 0
                                        child.ignoresMouseEvents = true
                                    }
                                }
                                try await settle { picker.accessibilityValue() as? String != old }
                                #expect(peer.bodies.isEmpty && accepted == nil)
                            }
                            try await press("comparison-scope-share-all")
                            try await settle { node("comparison-send-once")?.isAccessibilityEnabled?() == true }
                            try snapshot("shared-parts")
                            try await press("comparison-scope-reset")
                            try await settle { node("comparison-send-once")?.isAccessibilityEnabled?() == false }
                            try await pick(1, 1)
                            try await pick(2, 0)
                            try await pick(0, separate ? 0 : 1)
                            #expect(node("comparison-send-once")?.isAccessibilityEnabled?() == false)
                            try await pick(3, 4)
                            try await pick(0, separate ? 1 : 0)
                            try await settle { node("comparison-scope-destinations") != nil }
                            if copies {
                                try await settle { node("comparison-copy-3") != nil }
                                #expect(node("comparison-send-once")?.isAccessibilityEnabled?() == false)
                                try snapshot("copy-unapproved")
                                try await press("comparison-copy-location")
                                try await Task.sleep(for: .milliseconds(250))
                                try snapshot("copy-review")
                                try await press("comparison-copy-approval")
                                try await settle { node("comparison-send-once")?.isAccessibilityEnabled?() == true }
                                try await pick(1, 0)
                                try await settle { node("comparison-send-once")?.isAccessibilityEnabled?() == false }
                                try await pick(1, 1)
                                try await press("comparison-copy-location")
                                try await Task.sleep(for: .milliseconds(250))
                                #expect(node("comparison-send-once")?.isAccessibilityEnabled?() == false)
                                try snapshot("copy-invalidated")
                                try await press("comparison-copy-approval")
                                try await settle { node("comparison-send-once")?.isAccessibilityEnabled?() == true }
                                #expect(peer.bodies.isEmpty && accepted == nil)
                            }
                            try snapshot("reselected")
                            try await press("comparison-send-once")
                            try await settle { accepted != nil }
                            let grant = try #require(accepted)
                            #expect(grant.withheldIndices == [2] && grant.delivery.separateChecks == separate)
                            #expect(grant.matchesOriginal(text) && peer.bodies.isEmpty)
                            let parts = review.draft.slots
                            let raw = review.draft.originals
                            #expect(grant.delivery.conditions.map(\.audience) == [.secondAndMain, .firstAndMain])
                            let first = grant.delivery.question(for: .first)
                            let second = grant.delivery.question(for: .second)
                            #expect(first.contains(parts[1]) && first.contains(raw[0]) && !first.contains(parts[0]) && !first.contains(raw[1]))
                            #expect(second.contains(parts[0]) && second.contains(raw[1]) && !second.contains(parts[1]) && !second.contains(raw[0]))
                            if copies {
                                #expect(first.components(separatedBy: parts[2]).count == 2 && !second.contains(parts[2]))
                                #expect(grant.text.components(separatedBy: parts[2]).count == 2)
                            }
                            for part in [parts[0], parts[1]] + raw {
                                #expect(grant.text.contains(part) && !grant.delivery.question(for: .planning).contains(part))
                            }
                            try #require(await peer.send(grant))
                            #expect(peer.submissions.count == 1 && peer.bodies.allSatisfy { !$0.contains("Cedar719") })
                            let submission = try #require(peer.submissions.first)
                            #expect(submission.text == grant.text && submission.selection.delivery == grant.delivery)
                            // Check the exact protocol flags for this comparison.
                            // No other tool or source grant may be added.
                            var baseline = submission.selection
                            baseline.delivery = nil
                            try #require(baseline.isolatedComparison)
                            var expected = review.target.initialSelection(7)
                            expected.lookup = true
                            expected.subagents = true
                            expected.delivery = grant.delivery
                            let encoder = AppJSON.encoder()
                            encoder.outputFormatting = .sortedKeys
                            let actualBytes = try encoder.encode(submission.selection)
                            let expectedBytes = try encoder.encode(expected)
                            #expect(actualBytes == expectedBytes)
                            #expect(review.draft.choices.allSatisfy { $0 == nil } && grant.matchesOriginal(text))
                            return
                        }
                        try await settle { node("comparison-scope-originals") != nil }
                        let choice = try #require(node("comparison-scope-originals"))
                        try #require(choice.accessibilityPerformPress?() == true)
                        try await settle { node("comparison-send-once")?.isAccessibilityEnabled?() == true }
                        #expect(accepted == nil && peer.bodies.isEmpty)
                        try snapshot("approved")
                        let button = try #require(node("comparison-send-once"))
                        try #require(button.accessibilityPerformPress?() == true)
                        try await settle { accepted != nil }
                        let grant = try #require(accepted)
                        #expect(grant.hasWithheld && !grant.text.contains("Cedar719"))
                        #expect(grant.delivery.conditions.isEmpty)
                        #expect(await peer.send(grant))
                        #expect(peer.submissions.count == 1 && peer.bodies.allSatisfy { !$0.contains("Cedar719") })
                        #expect(grant.delivery.separateChecks == separate)
                        if separate {
                            let whole = try #require(ChatWholeReview(guardID: UUID(), original: text, target: review.target,
                                approval: review.approval, selection: nil, recipient: review.recipient,
                                localHost: false, previouslyWithheld: grant.withheldIndices))
                            var full: ChatWholeGrant?
                            let screen = ChatWholeReviewSheet(review: whole, current: true, load: {
                                ContextOptions(revision: 7, items: [], supportsMessageOnly: true)
                            }, decide: { full = $0 })
                                .frame(width: size.width, height: size.height)
                                .background(DesktopSurface.content(in: scheme))
                                .desktopColors().defaultAppStorage(preferences)
                                .environment(\.desktopTypography, type)
                                .environment(\.colorScheme, scheme)
                                .environment(\.locale, L10n.locale)
                                .font(type.uiFont(.body))
                            host.rootView = AnyView(screen)
                            try await settle { node("comparison-whole-confirm")?.isAccessibilityEnabled?() == true }
                            let wholeConfirm = try #require(node("comparison-whole-confirm"))
                            let label = zh ? "确认并发送全文" : "Confirm and send full text"
                            #expect(wholeConfirm.accessibilityLabel?() == label || wholeConfirm.accessibilityTitle?() == label)
                            try snapshot("whole")
                            #expect(full == nil && peer.submissions.count == 1)
                            let back = try #require(node("comparison-whole-keep"))
                            try #require(back.accessibilityPerformPress?() == true)
                            #expect(full == nil && peer.submissions.count == 1)

                            let question = zh ? "请核对两份清单里的交货日期。" : "Check the delivery date in both lists."
                            let shared = try #require(try peer.prepareShared(question))
                            var confirmed: ChatSharedSubagentGrant?
                            var cancelled = false
                            @MainActor func showShared(_ current: Bool) {
                                let content = ChatSharedSubagentReviewSheet(review: shared, current: current) { value in
                                    confirmed = value
                                    cancelled = value == nil
                                }
                                .frame(width: size.width, height: size.height)
                                .background(DesktopSurface.content(in: scheme))
                                .desktopColors().defaultAppStorage(preferences)
                                .environment(\.desktopTypography, type)
                                .environment(\.colorScheme, scheme)
                                .environment(\.locale, L10n.locale)
                                .font(type.uiFont(.body))
                                host.rootView = AnyView(content)
                            }
                            showShared(false)
                            try await settle { node("shared-checks-confirm")?.isAccessibilityEnabled?() == false }
                            #expect(confirmed == nil && !cancelled && peer.submissions.count == 1)
                            showShared(true)
                            try await settle { node("shared-checks-confirm")?.isAccessibilityEnabled?() == true }
                            let shareLabel = zh ? "允许整条分工并继续发送" : "Allow subtasks and continue sending"
                            let action = try #require(node("shared-checks-confirm"))
                            #expect(action.accessibilityLabel?() == shareLabel || action.accessibilityTitle?() == shareLabel)
                            try snapshot("shared")
                            let cancel = try #require(node("shared-checks-cancel"))
                            try #require(cancel.accessibilityPerformPress?() == true)
                            try await settle { cancelled }
                            #expect(confirmed == nil && peer.submissions.count == 1)
                            showShared(true)
                            try await settle { node("shared-checks-confirm")?.isAccessibilityEnabled?() == true }
                            let allow = try #require(node("shared-checks-confirm"))
                            try #require(allow.accessibilityPerformPress?() == true)
                            try await settle { confirmed != nil }
                            var approval = shared.approval
                            approval.shared = confirmed
                            peer.acceptShared = true
                            try #require(await peer.workspace.send(question, in: peer.chat.id, modelID: peer.model.id,
                                                                   approveCloud: true, approval: approval))
                            #expect(peer.submissions.count == 2)
                            #expect(peer.submissions.last?.selection.sharedSubagentInput?.matches(question) == true)
                        }
                    }
                }
            }
        }
    }
}
#endif

#if DEBUG
extension SubagentComparisonDesktopTests {
    @Test(arguments: [false, true], [false, true])
    func withheldSupplementHasNoMessageTitleOrSubmissionCopy(_ local: Bool, _ first: Bool) async throws {
        try await isolated(newChat: first, local: local) { peer in
            let contents = """
            Compare arrival dates.
            Do not show the following supplement to either reviewer.
            OrchardData731.
            I1: 32 seats, total 448.
            I2: 30 seats, total 510.
            """
            let review = try peer.review(contents, supported: true, separate: !first)
            var draft = review.draft
            try #require(draft.choices.count == 3 && draft.choices.allSatisfy { $0 == nil })
            #expect(ChatComparisonGrant(review, edited: draft) == nil)
            draft.choices = [.withheld, .withheld, .main]
            let mainOnly = try #require(ChatComparisonGrant(review, edited: draft))
            #expect(mainOnly.text.contains("OrchardData731") && !mainOnly.text.contains("following supplement"))
            for role in [ComparisonDelivery.Role.planning, .first, .second] {
                #expect(!mainOnly.delivery.question(for: role).contains("OrchardData731"))
            }
            #expect(peer.probes.isEmpty && peer.bodies.isEmpty)
            draft.withholdAll()
            let grant = try #require(ChatComparisonGrant(review, edited: draft))
            #expect(grant.withheldIndices == [0, 1, 2] && grant.delivery.conditions.isEmpty)
            #expect(!grant.matchesOriginal(contents + " Revised."))
            let id = peer.chat.id
            if first {
                let creation = ChatRequest.opening(grant.text, in: peer.chat, id: id,
                    selection: peer.workspace.turnSelections[id], attached: false)
                #expect(!creation.automaticallyTitle)
                try #require(await peer.workspace.createChat(creation) == id)
            }
            try #require(await peer.send(grant, first: first))
            let recorded = try #require(peer.workspace.state.chats.first)
            #expect(peer.submissions.count == 1 && recorded.messages.last?.text == grant.text)
            #expect(grant.text.contains("448") && grant.text.contains("510"))
            for raw in peer.bodies + [recorded.title, grant.text] {
                #expect(!raw.contains("OrchardData731") && !raw.contains("following supplement") && !raw.contains("Compare arrival dates"))
            }
        }
    }
}
#endif
