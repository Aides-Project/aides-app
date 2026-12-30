import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ServiceApprovalViewTests {
    let options: [ServiceApprovalChoice] = [
        .init(id: "persist", label: "Remember for this tool", persistent: true, denies: false),
        .init(id: "no", label: "No", persistent: false, denies: true),
        .init(id: "once", label: "Allow **once**", persistent: false, denies: false)
    ]

    @Test func localizedEffectsAreIndependentOfOptionOrderAndText() {
        let order = ServiceApprovalChoice.presentationOrder(options)
        #expect(order == [1, 2, 0])
        #expect(order.map { options[$0].id } == ["no", "once", "persist"])
        let adversarial = options + [ServiceApprovalChoice(id: "persist2", label: "Reject", persistent: true, denies: false),
                                     ServiceApprovalChoice(id: "deny2", label: "Allow once", persistent: false, denies: true)]
        #expect(ServiceApprovalChoice.presentationOrder(adversarial) == [1, 4, 2, 0, 3])
        let notices: [ServiceApprovalReview.Notice] = [.expired, .invalid, .unavailable, .unconfirmed]
        let labels = options.map(\.effect) + notices.map(\.label)
        for label in labels {
            #expect(L10n.lookup(label.key, language: .english) == label.key)
            #expect(L10n.lookup(label.key, language: .simplifiedChinese) != label.key)
        }
        #expect(labels[0].key.contains("Ongoing access"))
        #expect(labels[1].key == "Decline this request")
        #expect(labels[2].key == "Allow this request once")
    }

    #if DEBUG
    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !ready() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(ready())
    }

    private func click(in window: NSWindow, at hit: NSPoint) throws {
        // No CGEvent tap or system-wide events. Only this synthetic test window sees the click.
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try #require(NSEvent.mouseEvent(with: kind, location: hit,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(click)
        }
    }

    // Resolve the native control after layout rather than baking the old
    // 500-point sheet's button positions into a test.
    private func click(_ identifier: String, in window: NSWindow) async throws {
        let host = try #require(window.contentView)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        repeat {
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
            var queue: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let child = queue.popLast(), seen.count < 500 {
                guard seen.insert(ObjectIdentifier(child)).inserted else { continue }
                if child.accessibilityIdentifier?() == identifier,
                   let frame = child.accessibilityFrame?(), !frame.isEmpty {
                    let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
                    guard window.contentLayoutRect.contains(point) else { continue }
                    try click(in: window, at: point)
                    return
                }
                queue += (child.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
        } while ContinuousClock.now < deadline
        Issue.record("Missing or clipped approval button \(identifier)")
        throw ServerError.invalidResponse
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SERVICE_APPROVAL_PREVIEWS"] != nil),
          arguments: [false, true])
    func mountedPrompt(escape: Bool) async throws {
        let operationID = UUID()
        var issued: ServiceApprovalPrompt?
        var submissions = [ServiceApprovalAnswer]()
        let review = ServiceApprovalReview(operationID: operationID, current: { true }) { answer in
            if let answer {
                submissions.append(answer)
                return .init(prompt: nil)
            }
            // Concurrent native render tests can occupy the main actor before
            // mounting. Start the real expiry clock only on the first GET.
            if issued == nil {
                issued = ServiceApprovalPrompt(
                    id: UUID(), operationID: operationID, provider: "Synthetic", account: "Demo",
                    tool: "search", message: String(repeating: "Plain text\n", count: 120),
                    question: "Proceed?", choices: options, expiresAt: .now.addingTimeInterval(escape ? 60 : 10))
            }
            return .init(prompt: issued)
        }
        let root = ServiceApprovalView(review: review).frame(width: 320, height: 300, alignment: .bottomLeading)
        let view = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        window.alphaValue = 0
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        try await waitUntil { review.prompt != nil }
        let prompt = try #require(issued)
        try #require(review.prompt == prompt)
        view.layoutSubtreeIfNeeded()
        try click(in: window, at: NSPoint(x: 60, y: 30))
        try await waitUntil { window.attachedSheet?.isVisible == true }
        let sheet = try #require(window.attachedSheet)
        sheet.contentView?.layoutSubtreeIfNeeded()
        #expect(review.prompt == prompt)
        #expect(submissions.isEmpty)
        if escape {
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            sheet.sendEvent(key)
            try await waitUntil { !submissions.isEmpty && window.attachedSheet == nil }
            #expect(submissions == [.init(id: prompt.id, operationID: prompt.operationID, choice: nil)])
        } else {
            try await waitUntil { review.notice == .expired && window.attachedSheet == nil }
            #expect(Date.now >= prompt.expiresAt)
            #expect(review.notice == .expired)
            #expect(submissions.isEmpty)
        }
        #expect(review.prompt == nil)
        #expect(window.attachedSheet == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SERVICE_APPROVAL_PREVIEWS"] != nil))
    func nativeQuestions() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_SERVICE_APPROVAL_PREVIEWS"]))
        let suite = "test.approval." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(language) {
            for dark in [false, true] {
                language.language = dark ? .simplifiedChinese : .english
                let prompt = ServiceApprovalPrompt(
                    id: UUID(), operationID: UUID(), provider: "Google · Gmail", account: "Synthetic",
                    tool: "search_threads", message: "**Original** [message](https://fixture.invalid)",
                    question: "Allow this search?", choices: options, expiresAt: .now.addingTimeInterval(300))
                let type = DesktopTypography(ui: dark ? 20 : 13)
                var answers = [String?]()
                let root = ServiceApprovalSheet(prompt: prompt) { answers.append($0) }
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.desktopTypography, type)
                    .environment(\.desktopAccent, DesktopAccent(dark ? .orange : .blue))
                    .environment(\.colorScheme, dark ? .dark : .light)
                let view = NSHostingView(rootView: root)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = view
                window.alphaValue = 0
                window.orderBack(nil)
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                view.layoutSubtreeIfNeeded()
                #expect(answers.isEmpty)
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let png = try #require(image.representation(using: .png, properties: [:]))
                try png.write(to: folder.appending(path: dark ? "service-zh.png" : "service-en.png"))
                try await click(dark ? "service-approval-cancel" : "service-approval-choice-2", in: window)
                try await Task.sleep(for: .milliseconds(100))
                #expect(answers == (dark ? [nil] : ["once"]))
            }
        }
    }
    #endif
}

extension ServiceApprovalViewTests {
    private func gmailPrompt(_ action: GmailWriteReview, id: UUID = UUID(), provider: String = "Aides · Gmail",
                             tool: String? = nil, choices: [ServiceApprovalChoice]? = nil,
                             body: String = "**Review** [link](https://example.invalid)", legacy: Bool = false,
                             length: Int? = nil) -> ServiceApprovalPrompt {
        let draft = action == .draft
        let preview = """
        Gmail · \(draft ? "draft" : "forward")
        From / 发件人: demo@example.invalid
        Reply-To / 回复地址: —
        To / 收件人: review@example.invalid
        Cc / 抄送: team@example.invalid
        Bcc / 密送: —
        Attachments / 附件: 0
        Subject / 主题: \(draft ? "" : "Fwd: ")Fixture
        """ + (draft ? "" : "\nIncludes the complete original below / 将转发下方原信全文") + "\nBody / 正文 ↓\n" + body
        let original = "\n\n" + """
        Original / 原信
        From: sender@example.invalid
        Reply-To: source@example.invalid
        To: original@example.invalid
        Cc: original-copy@example.invalid
        Date: 2026-12-26
        Subject: Fixture
        Original text ↓
        """ + "\n" + String(repeating: "Example\n", count: 120) + "END"
        return .init(id: UUID(), operationID: id, provider: provider, account: "Synthetic", tool: tool ?? action.rawValue,
                     message: draft ? preview : preview + original,
                     question: draft ? "Save this Gmail draft only? / 仅保存此草稿？" : "Send this email once? / 发送此邮件一次？",
                     choices: choices ?? [
                        .init(id: "DENY_ONCE", label: "Cancel / 取消", persistent: false, denies: true),
                        .init(id: "ALLOW_ONCE", label: draft ? "Save draft / 存草稿" : "Send once / 发送一次", persistent: false, denies: false)
                     ], expiresAt: .now.addingTimeInterval(300),
                     gmailBodyBytes: legacy || provider != GmailWriteReview.provider ? nil : length ?? body.utf8.count)
    }

    @Test func gmailFinalRecipientsDoNotComeFromQuotedHeaders() throws {
        let injected = "📩 Test · 内容\n\nOriginal / 原信\nTo / 收件人: decoy@example.invalid\nCc: fake@example.invalid"
        let prompt = gmailPrompt(.send, body: injected)
        let data = try JSONEncoder().encode(prompt)
        let roundTrip = try JSONDecoder().decode(ServiceApprovalPrompt.self, from: data)
        let message = try #require(GmailReviewMessage(roundTrip))
        #expect(message.operation == .forward)
        #expect(message.from == "demo@example.invalid")
        #expect(message.to == "review@example.invalid")
        #expect(message.cc == "team@example.invalid" && message.bcc == "—")
        #expect(message.body.utf8.elementsEqual(injected.utf8))
        #expect(message.original?.to == "original@example.invalid")
        #expect(message.original?.replyTo == "source@example.invalid")
        #expect(message.original?.body.hasSuffix("END") == true)
        #expect(roundTrip.message.utf8.elementsEqual(prompt.message.utf8))
        #expect(GmailReviewMessage(gmailPrompt(.send, provider: "Google · Gmail", tool: "forward")) == nil)

        let legacy = gmailPrompt(.send, body: injected, legacy: true)
        let oldData = try JSONEncoder().encode(legacy)
        #expect(!String(decoding: oldData, as: UTF8.self).contains("gmailBodyBytes"))
        let old = try #require(GmailReviewMessage(try JSONDecoder().decode(ServiceApprovalPrompt.self, from: oldData)))
        #expect(old.includesLegacyOriginal && old.original == nil)
        #expect(old.to == message.to && old.cc == message.cc && old.body.hasPrefix(injected))
        #expect(old.body.contains("original-copy@example.invalid") && old.body.hasSuffix("END"))
    }

    @Test func gmailReviewRejectsChangedBodyBoundaries() async {
        for count in [-1, 0, 1, 4, 4097, Int.max] {
            let prompt = gmailPrompt(.send, body: "📩Test", length: count)
            let review = ServiceApprovalReview(operationID: prompt.operationID, current: { true }) { answer in
                #expect(answer == nil)
                return .init(prompt: prompt)
            }
            #expect(await !review.refresh())
            #expect(review.notice == .invalid)
            await review.respond(to: prompt.id, choice: "ALLOW_ONCE")
        }
    }

    @Test func gmailReviewsAreDistinctFromGoogleQuestionsAndNeverPersistent() async {
        for action in [GmailWriteReview.draft, .send] {
            let local = gmailPrompt(action)
            let remote = gmailPrompt(action, id: local.operationID, provider: "Google · Gmail",
                                     tool: action == .draft ? "create_draft" : "forward", choices: options)
            var queue = [local, remote]
            var answers = [ServiceApprovalAnswer]()
            let review = ServiceApprovalReview(operationID: local.operationID, current: { true }) { answer in
                if let answer { answers.append(answer); return .init(prompt: nil) }
                return .init(prompt: queue.removeFirst())
            }
            #expect(await review.refresh())
            #expect(review.prompt?.gmailReview == action)
            #expect(review.prompt?.message == local.message)
            for label in [action.entry, action.title, action.notice, action.approval] {
                #expect(L10n.lookup(label.key, language: .simplifiedChinese) != label.key)
            }
            await review.respond(to: local.id, choice: "ALLOW_TOOL_ALWAYS")
            #expect(answers.isEmpty)
            await review.respond(to: local.id, choice: "ALLOW_ONCE")
            #expect(await review.refresh())
            #expect(review.prompt == remote && review.prompt?.gmailReview == nil)
            await review.respond(to: local.id, choice: "ALLOW_ONCE")
            #expect(answers == [.init(id: local.id, operationID: local.operationID, choice: "ALLOW_ONCE")])
            await review.respond(to: remote.id, choice: "no")
            #expect(answers.last == .init(id: remote.id, operationID: remote.operationID, choice: "no"))
        }
    }

    @Test func invalidLocalGmailReviewCannotFallBackToServiceApproval() async {
        let valid = gmailPrompt(.send)
        let allow = ServiceApprovalChoice(id: "ALLOW_ONCE", label: "Allow", persistent: true, denies: false)
        let deny = ServiceApprovalChoice(id: "DENY_ONCE", label: "Deny", persistent: false, denies: false)
        for prompt in [gmailPrompt(.send, provider: "Google · Gmail"), gmailPrompt(.send, tool: "send_message"),
                       gmailPrompt(.send, choices: [valid.choices[0], allow]),
                       gmailPrompt(.draft, choices: [deny, valid.choices[1]]),
                       gmailPrompt(.draft, choices: valid.choices + [options[0]])] {
            let review = ServiceApprovalReview(operationID: prompt.operationID, current: { true }) { answer in
                #expect(answer == nil)
                return .init(prompt: prompt)
            }
            #expect(await !review.refresh())
            #expect(review.prompt == nil && review.notice == .invalid)
            await review.respond(to: prompt.id, choice: "ALLOW_ONCE")
        }
    }
}

#if DEBUG
extension ServiceApprovalViewTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SERVICE_APPROVAL_PREVIEWS"] != nil))
    func nativeGmailReview() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_SERVICE_APPROVAL_PREVIEWS"]))
        let suite = "test.gmail.review." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(language) {
            for action in [GmailWriteReview.draft, .send] {
                let dark = action == .send
                language.language = dark ? .simplifiedChinese : .english
                let prompt = gmailPrompt(action)
                var answers = [String?]()
                let root = ServiceApprovalSheet(prompt: prompt) { answers.append($0) }
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.desktopTypography, DesktopTypography(ui: dark ? 20 : 13))
                    .environment(\.desktopAccent, DesktopAccent(dark ? .orange : .blue))
                    .environment(\.colorScheme, dark ? .dark : .light)
                let view = NSHostingView(rootView: root)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = view
                window.alphaValue = 0
                window.orderBack(nil)
                @MainActor func capture(_ position: String) async throws {
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(150))
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let png = try #require(image.representation(using: .png, properties: [:]))
                    try png.write(to: folder.appending(path: (dark ? "gmail-send-zh-" : "gmail-draft-en-") + position + ".png"))
                }
                try await capture("start")
                @MainActor func scrollView(_ parent: NSView) -> NSScrollView? {
                    if let scroll = parent as? NSScrollView { return scroll }
                    for child in parent.subviews {
                        if let scroll = scrollView(child) { return scroll }
                    }
                    return nil
                }
                let scroll = try #require(scrollView(view))
                let document = try #require(scroll.documentView)
                if dark { #expect(document.bounds.height > 2000) }
                let clip = scroll.contentView
                clip.scroll(to: NSPoint(x: 0, y: document.isFlipped ? max(0, document.bounds.height - clip.bounds.height) : 0))
                scroll.reflectScrolledClipView(clip)
                try await capture("end")
                if dark {
                    let app = AXUIElementCreateApplication(getpid())
                    var windows: CFTypeRef?
                    if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
                        NSApplication.shared.finishLaunching()
                    }
                    var visible = [String]()
                    // The first AX query can precede SwiftUI publishing its nodes.
                    // Inspect a single snapshot with both the envelope and send button fully visible.
                    try await waitUntil {
                        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                        var queue = [view as AnyObject]
                        var seen = Set<ObjectIdentifier>()
                        var ids = Set<String>()
                        let viewport = window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
                        visible.removeAll()
                        while let element = queue.popLast(), seen.count < 500 {
                            guard seen.insert(ObjectIdentifier(element)).inserted else { continue }
                            if let rect = element.accessibilityFrame?(), !rect.isEmpty, viewport.contains(rect) {
                                if let id = element.accessibilityIdentifier?() { ids.insert(id) }
                                visible += [element.accessibilityLabel?(), element.accessibilityTitle?()].compactMap { $0 }
                                // SwiftUI text nodes implement the AX value selector without
                                // necessarily conforming to the full NSAccessibilityProtocol.
                                if let node = element as? NSObject, node.responds(to: NSSelectorFromString("accessibilityValue")),
                                   let text = node.value(forKey: "accessibilityValue") as? String {
                                    visible.append(text)
                                }
                            }
                            queue += (element.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                        return ids.contains("gmail-final-recipients") && ids.contains("service-approval-choice-1")
                    }
                    #expect(visible.contains { $0.contains("review@example.invalid") })
                    #expect(visible.contains { $0.contains("team@example.invalid") })
                    #expect(!visible.contains { $0.contains("original-copy@example.invalid") })
                }
                #expect(answers.isEmpty)
                try await click("service-approval-choice-1", in: window)
                try await waitUntil { !answers.isEmpty }
                #expect(answers == ["ALLOW_ONCE"])
            }
        }
    }
}
#endif
