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
    private let original = """
    Compare both offers.
    Keep the cap at 520.
    Memo Cedar719.
    Quote A: 32 seats, total 448.
    Quote B: 30 seats, total 510.
    """

    private func isolated(newChat: Bool = false,
                          _ body: @MainActor (ComparisonDesktopPeer) async throws -> Void) async throws {
        let peer = try ComparisonDesktopPeer(newChat: newChat)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ComparisonDesktopTransport.self]
        config.urlCache = nil
        let session = URLSession(configuration: config)
        ComparisonDesktopTransport.peers[peer.device] = peer
        defer {
            peer.workspace.stopTestPeer()
            session.invalidateAndCancel()
            ComparisonDesktopTransport.peers[peer.device] = nil
        }
        try await ServerClient.$testSession.withValue(session) {
            let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
            try peer.workspace.activateTestPeer(.init(state: peer.state, cursor: cursor, progress: []), device: peer.device)
            peer.workspace.files.stop()
            try await body(peer)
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
                #expect(!opening.contains("520") && !opening.contains("448") && !opening.contains("Cedar719"))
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

    @Test func hidingAnInstructionDoesNotLiftALocalOnlyRestriction() async throws {
        try await isolated { peer in
            for prefix in ["仅本机。", "Local processing only."] {
                let text = prefix + "\n" + original
                try #require(CloudDeliveryRestriction.applies(to: text))
                let review = try peer.review(text)
                var hidden = review.draft
                hidden.withholdAll()
                let grant = ChatComparisonGrant(review, edited: hidden)
                #expect(grant == nil)
            }
            #expect(peer.bodies.isEmpty)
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
            #expect(whole("仅本机。\n" + original) == nil)
            #expect(whole("Local processing only.\n" + original) == nil)
            #expect(whole("不要让主模型看见附记。\n" + original) == nil)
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
                #expect(!opening.contains("Cedar719") && !opening.contains("448"))
            }
            let prior = peer.messagePaths.count
            func send(_ text: String, _ approval: ChatSubmissionApproval) async -> Bool {
                await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: true,
                                     draftID: newChat ? chat : nil, approval: approval)
            }
            #expect(await !send(original + " changed", seen))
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

    @Test func missingRouteNeverFallsBack() async throws {
        try await isolated { peer in
            let grant = try approved(peer.review(original))
            peer.outcome = .unsupported
            #expect(await !peer.send(grant))
            #expect(peer.workspace.turnSelections[peer.chat.id]?.subagents == true)
            #expect(peer.workspace.error == ChatComparisonReview.unsupported)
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

@MainActor private final class ComparisonDesktopPeer {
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
    var submissions = [Submission]()
    var opening: String?
    var messagePaths = [String]()
    var bodies = [String]()

    init(newChat: Bool) throws {
        var initial = AppState()
        let connection = CloudPreviewData.save(.chatGPTSubscription, to: &initial)
        let enabled = initial.enableCloudConnection(connection)
        try #require(enabled)
        let profile = try #require(initial.chatModels.first { $0.connectionID == connection })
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
            originalDigest: ChatComparisonReview.digest(original))
    }

    func send(_ grant: ChatComparisonGrant, text: String? = nil, first: Bool = false) async -> Bool {
        var approval = workspace.submissionApproval(for: chat)
        approval.comparison = grant
        return await workspace.send(text ?? grant.text, in: chat.id, modelID: model.id,
                                    approveCloud: true, draftID: first ? chat.id : nil, approval: approval)
    }

    func receive(_ path: String, _ body: Data) throws -> Int {
        let wire = String(decoding: body, as: UTF8.self)
        bodies.append(wire)
        if path == "/api/v1/chats" {
            opening = wire
            state.chats.append(chat)
        } else {
            messagePaths.append(path)
            let action = acceptWhole ? "message-only" : "comparison-v2"
            guard path == "/api/v1/chats/\(chat.id.uuidString)/\(action)" else { return 404 }
            let input = try AppJSON.decoder().decode(Submission.self, from: body)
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
        guard let url = request.url, let host = url.host, host.hasSuffix(".example.invalid"),
              let id = UUID(uuidString: String(host.prefix(36))), let peer = Self.peers[id]
        else { throw ServerError.invalidAddress }
        let status: Int
        if request.httpMethod == "POST", url.path.hasPrefix("/api/v1/chats") || url.path.hasPrefix("/api/v1/threads") {
            status = try peer.receive(url.path, body())
        } else if url.path == "/api/v1/state" {
            if peer.outcome == .lostReceipt { throw URLError(.notConnectedToInternet) }
            status = 200
        } else { return } // Unrelated subscription polls remain pending until teardown.
        let data = try status == 200 ? AppJSON.encoder().encode(peer.state) : AppJSON.encoder().encode(["reason":"Unknown route"])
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
        let localization = DesktopLocalization(preferences: preferences)
        try await DesktopLocalization.$shared.withValue(localization) {
            for locale in [AppLanguage.simplifiedChinese, .english] {
                localization.language = locale
                let zh = locale == .simplifiedChinese
                let scheme = zh ? ColorScheme.light : .dark
                let type = DesktopTypography(ui: 19)
                for separate in [false, true] {
                    let prefix = (zh ? "zh-light" : "en-dark") + (separate ? "-separate" : "")
                    try await isolated { peer in
                        let text = zh ? "比较两份报价。\n上限为 520 元。\n备注 Cedar719。\n报价甲：32 席合计 448 元。\n报价乙：30 席合计 510 元。" : original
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
                            try snapshot("whole")
                            #expect(full == nil && peer.submissions.count == 1)
                            let back = try #require(node("comparison-whole-keep"))
                            try #require(back.accessibilityPerformPress?() == true)
                            #expect(full == nil && peer.submissions.count == 1)
                        }
                    }
                }
            }
        }
    }
}
#endif
