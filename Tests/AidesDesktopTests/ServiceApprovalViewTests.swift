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
        let root = ServiceApprovalView(review: review).frame(width: 320, height: 60)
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
                try click(in: window, at: dark ? NSPoint(x: 450, y: 30) : NSPoint(x: 120, y: 108))
                try await Task.sleep(for: .milliseconds(100))
                #expect(answers == (dark ? [nil] : ["once"]))
            }
        }
    }
    #endif
}
