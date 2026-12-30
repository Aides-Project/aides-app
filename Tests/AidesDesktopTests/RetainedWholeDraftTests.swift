#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Same bindings as a restored chat window. All subsequent edits, removal
/// and review actions go through the actual composer.
private struct RetainedWholeWindow: View {
    let workspace: Workspace
    let chat: Chat
    @ViewState var draft: String
    @ViewState var originals: [ComparisonOriginal]
    @ViewState var marker: ComparisonDraftGuard
    @ViewState var files = [ChatFileAttachment]()

    var body: some View {
        ChatView(workspace: workspace, chat: chat, draft: $draft, draftAttachments: $files,
                 composition: nil, comparisonOriginals: $originals, comparisonGuard: $marker)
    }
}

extension FollowUpInteractionTests {
    enum WholeDraftEntry: CaseIterable { case protected, restoreEnglish, restoreChinese }

    @Test(arguments: WholeDraftEntry.allCases)
    func retainedWholeDraftRequiresFreshConfirmation(_ entry: WholeDraftEntry) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let zh = entry == .restoreChinese
        let name = "whole-composer.fixture." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let locale = DesktopLocalization(preferences: prefs)
        locale.language = zh ? .simplifiedChinese : .english
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var arguments = previous
        arguments["aides.language"] = locale.language.rawValue
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }

        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        peer.state.tasks = []
        peer.state.chats[0].messages = []
        let item = TurnOption(UUID(), .reference, zh ? "早期报价" : "Earlier quote", "Fixture", eligible: true)
        let options = ContextOptions(revision: 8, items: [item], supportsMessageOnly: true)
        peer.contextOptions = options
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await DesktopLocalization.$shared.withValue(locale) {
            try await ServerClient.$testSession.withValue(peer.session) {
                try peer.activateWindow(workspace)
                workspace.files.stop()
                let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
                var choice = target.initialSelection(options.revision)
                choice.approved = [item.id]
                choice.documents = [item.id]
                try #require(target.accepts(choice, in: options))
                workspace.turnSelections[peer.chat.id] = choice
                try await checkWholeDraft(entry, workspace: workspace, peer: peer, original: choice,
                                          item: item.id, preferences: prefs)
            }
        }
    }

    private func checkWholeDraft(_ entry: WholeDraftEntry, workspace: Workspace, peer: FollowWindowPeer,
                                 original: TurnSelection, item: UUID, preferences: UserDefaults) async throws {
        _ = NSApplication.shared
        let zh = entry == .restoreChinese
        let restored = entry != .protected
        let text = zh ? "内部编号 Maple-428。\nI1: 青禾报价 120 元。\nI2: 云杉报价 140 元。"
                      : "Internal code Maple-428.\nI1: Aspen quoted $120.\nI2: Cedar quoted $140."
        let pair = try #require(ComparisonDraft.inline(text))
        try #require(pair.slots.count == 1)
        var marker = ComparisonDraftGuard()
        if !restored { marker.protect() }
        let originals = restored ? [ComparisonOriginal(text: text, withheld: [0])] : []
        let chat = peer.chat
        let size = NSSize(width: 510, height: 760)
        let scheme: ColorScheme = zh ? .light : .dark
        let type = DesktopTypography(ui: 16)
        let root = RetainedWholeWindow(workspace: workspace, chat: chat, draft: restored ? "" : text,
                                       originals: originals, marker: marker)
            .buttonStyle(.desktopFlat)
            .menuStyle(.borderlessButton)
            .frame(width: size.width, height: size.height)
            .background(DesktopSurface.chat(in: scheme))
            .environment(\.desktopTypography, type)
            .environment(\.desktopAccent, DesktopAccent(.blue))
            .environment(\.colorScheme, scheme)
            .environment(\.locale, L10n.locale)
            .font(type.uiFont(.body))
            .defaultAppStorage(preferences)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: zh ? .aqua : .darkAqua)
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        @MainActor func settle(_ ready: @MainActor () -> Bool, at location: Testing.SourceLocation = #_sourceLocation) async throws {
            let end = ContinuousClock.now + .seconds(5)
            repeat {
                try await Task.sleep(for: .milliseconds(60))
                _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                host.layoutSubtreeIfNeeded()
                if ready() { return }
            } while ContinuousClock.now < end
            let reached = ready()
            try #require(reached, sourceLocation: location)
        }
        @MainActor func node(_ id: String, in pane: NSView) -> AnyObject? {
            pane.layoutSubtreeIfNeeded()
            if let container = pane.window {
                _ = pane.accessibilityHitTest(container.convertPoint(toScreen: .init(x: 24, y: 24)))
            }
            var result: AnyObject?
            _ = element(in: pane) {
                guard $0.accessibilityIdentifier?() == id else { return false }
                result = $0
                return true
            }
            return result
        }
        @MainActor func press(_ id: String, in pane: NSView, at location: Testing.SourceLocation = #_sourceLocation) async throws {
            try await settle({ node(id, in: pane)?.isAccessibilityEnabled?() == true }, at: location)
            try #require(node(id, in: pane)?.accessibilityPerformPress?() == true, sourceLocation: location)
        }
        @MainActor func editor(_ view: NSView) -> ComposerTextView? {
            if let field = view as? ComposerTextView { return field }
            for child in view.subviews { if let field = editor(child) { return field } }
            return nil
        }
        @MainActor func capture(_ pane: NSView, _ stage: String) throws {
            guard restored, let path = ProcessInfo.processInfo.environment["AIDES_COMPOSER_EVIDENCE"] else { return }
            try #require(path.hasPrefix("/"))
            let folder = URL(fileURLWithPath: path + "-whole", isDirectory: true)
            let url = folder.appending(path: (zh ? "zh-" : "en-") + stage + ".png")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            pane.layoutSubtreeIfNeeded()
            let image = try #require(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
            pane.cacheDisplay(in: pane.bounds, to: image)
            let png = try #require(image.representation(using: .png, properties: [:]))
            try png.write(to: url, options: .withoutOverwriting)
        }
        @MainActor func assertUnsent(at location: Testing.SourceLocation = #_sourceLocation) {
            #expect(peer.initialSubmissions.isEmpty && peer.initialBodies.isEmpty && peer.attempts.isEmpty,
                    sourceLocation: location)
            #expect(peer.chat.messages.isEmpty && peer.state.tasks.isEmpty && peer.referencePreviews.isEmpty,
                    sourceLocation: location)
            #expect(workspace.pendingSubmission(in: chat.id) == nil && workspace.pendingFollowUps[chat.id] == nil,
                    sourceLocation: location)
        }

        if restored { try await press("comparison-restore-original", in: host) }
        let remove = "chat-remove-reference-" + item.uuidString
        try await settle {
            editor(host)?.string == text && node(remove, in: host) != nil &&
                node("comparison-whole-reminder", in: host) != nil
        }
        let field = try #require(editor(host))
        let probes = peer.contextRequests
        try #require(probes > 0)
        try await press("chat-send-draft", in: host)
        try await settle { workspace.error == ChatWholeReview.blockedNotice }
        try #require(ChatReviewBaseline(original).matches(workspace.turnSelections[chat.id]))
        #expect(field.string == text && window.attachedSheet == nil && peer.contextRequests == probes)
        assertUnsent()
        try capture(host, "conflict")

        try await press(remove, in: host)
        try await settle {
            workspace.turnSelections[chat.id] == nil && node(remove, in: host) == nil &&
                node("comparison-whole-reminder", in: host) != nil
        }
        try #require(field.string == text && window.attachedSheet == nil && peer.contextRequests == probes)
        assertUnsent()
        try capture(host, "cleared")

        // Return requests review only. Cancelling it leaves the next attempt
        // subject to exactly the same requirement, even with no source chips.
        for attempt in 1...2 {
            if attempt == 1 { try pressReturn(field) }
            else { try await press("chat-send-draft", in: host) }
            try await settle { window.attachedSheet != nil }
            let sheet = try #require(window.attachedSheet)
            sheet.alphaValue = 0
            sheet.ignoresMouseEvents = true
            let pane = try #require(sheet.contentView)
            try await settle { node("comparison-whole-confirm", in: pane)?.isAccessibilityEnabled?() == true }
            #expect(peer.contextRequests == probes + attempt)
            if restored { #expect(node("comparison-whole-withheld", in: pane) != nil) }
            #expect(field.string.utf8.elementsEqual(text.utf8))
            assertUnsent()
            if attempt == 1 { try capture(pane, "review") }
            try await press("comparison-whole-keep", in: pane)
            try await settle { window.attachedSheet == nil && node("comparison-whole-reminder", in: host) != nil }
            #expect(field.string == text && workspace.turnSelections[chat.id] == nil)
            assertUnsent()
        }
    }
}
#endif
