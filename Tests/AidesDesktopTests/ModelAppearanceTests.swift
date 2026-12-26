#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
@Suite(.serialized)
struct ModelAppearanceTests {
    private func profile(_ name: String, kind: ProviderKind = .mlx, available: Bool = true) -> ModelProfile {
        .init(name: name, kind: kind, endpoint: "", model: name, downloadAvailable: available)
    }

    @Test func defaultAndReviewPreserveDistinctEmptyChoices() throws {
        let name = "aides.tests.model-choices-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        let locale = DesktopLocalization(preferences: preferences)
        let local = profile("Local")
        let offline = profile("Offline", available: false)
        let models = [local, offline, profile("Remote", kind: .openAI), profile("Legacy", kind: .ollama)]
        DesktopLocalization.$shared.withValue(locale) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                locale.language = language
                let first = LocalModelChoices.chat(defaultID: nil).options(for: local.id, in: models)
                #expect(first.map(\.value) == [nil, local.id])
                #expect(first.first?.title == (language == .english ? "Choose a local model" : "选择本地模型"))
                let saved = LocalModelChoices.chat(defaultID: local.id).options(for: local.id, in: models)
                #expect(saved.map(\.value) == [local.id])
                let stale = LocalModelChoices.chat(defaultID: offline.id).options(for: offline.id, in: models)
                #expect(stale.map(\.value) == [offline.id, local.id])
                #expect(stale.first?.disabled == true && stale.first?.title.contains("Offline") == true)
                let missing = LocalModelChoices.review.options(for: UUID(), in: models)
                #expect(missing.map(\.disabled) == [false, true, false])
                #expect(missing.first?.title == L10n.text("None"))
                let refinement = LocalModelChoices.refinement.options(for: local.id, in: models)
                #expect(refinement.map(\.value) == [nil, local.id])
                #expect(refinement.first?.title == L10n.text("Off"))
            }
        }
    }

    /// Keep both the settings window and its actual AppKit picker invisible.
    private final class Panel: NSPanel {
        override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) {
            childWin.alphaValue = 0
            childWin.ignoresMouseEvents = true
            super.addChildWindow(childWin, ordered: place)
        }
    }

    private func trigger(in view: NSView) -> DesktopPickerTrigger? {
        if let picker = view as? DesktopPickerTrigger,
           picker.accessibilityIdentifier() == "chat-settings-default-model" { return picker }
        for subview in view.subviews {
            if let value = trigger(in: subview) { return value }
        }
        return nil
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MODEL_APPEARANCE_WINDOWS"] != nil))
    func studyModelSettings() async throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_MODEL_APPEARANCE_WINDOWS"])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "aides.tests.model-appearance-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(DesktopTheme.study.rawValue, forKey: DesktopTheme.preferenceKey)
        let locale = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(locale) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                locale.language = language
                let chinese = language == .simplifiedChinese
                let type = DesktopTypography(ui: chinese ? 20 : 13)
                let style = DesktopPickerStyle(palette: DesktopTheme.study.palette(dark: chinese),
                                               typography: type, rtl: false)
                #expect(style.font == NSFont.systemFont(ofSize: type.uiSize, weight: .regular))
                // Deliberately unconnected. Never restore a workspace or configure a service.
                let workspace = Workspace()
                let model = profile("Example 4B")
                workspace.state.models = [model, profile("Example 8B")]
                let size = NSSize(width: chinese ? 340 : 680, height: 840)
                let page = ModelSettingsView(workspace: workspace, permissions: false, cloudDialog: .constant(nil),
                                             showsLocalCatalog: .constant(false), localModels: LocalModelLibrary())
                    .frame(width: size.width, height: size.height)
                    .background(style.palette.surface.color)
                    .font(type.uiFont(.body))
                    .environment(\.desktopTypography, type)
                    .buttonStyle(.desktopFlat)
                    .desktopColors()
                    .defaultAppStorage(prefs)
                    .environment(\.colorScheme, chinese ? .dark : .light)
                    .environment(\.locale, Locale(identifier: language.rawValue))
                let host = NSHostingView(rootView: page)
                let panel = Panel(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.appearance = NSAppearance(named: chinese ? .darkAqua : .aqua)
                panel.alphaValue = 0
                panel.ignoresMouseEvents = true
                panel.contentView = host
                defer { panel.close() }
                @MainActor func settle() async throws {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(120))
                    host.layoutSubtreeIfNeeded()
                }
                @MainActor func capture(_ view: NSView, _ state: String) throws {
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let png = try #require(image.representation(using: .png, properties: [:]))
                    try png.write(to: output.appending(path: "study-\(language.rawValue)-\(state).png"))
                }
                try await settle()
                let picker = try #require(trigger(in: host))
                let prompt = chinese ? "选择本地模型" : "Choose a local model"
                #expect(picker.accessibilityValue() as? String == prompt)
                #expect(picker.accessibilityRole() == .popUpButton)
                #expect(picker.bounds.height >= style.triggerHeight)
                try capture(host, "initial")
                try #require(picker.accessibilityPerformPress())
                let popup = try #require(panel.childWindows?.compactMap { $0 as? DesktopPickerPanel }.first)
                let menu = try #require(popup.contentView)
                let rows = try #require(menu.accessibilityChildren() as? [DesktopPickerButton])
                try #require(rows.count == 3)
                #expect(rows.map { $0.accessibilityLabel() } == [prompt, model.name, "Example 8B"])
                #expect(rows[0].isAccessibilitySelected())
                let hover = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
                    timestamp: 1, windowNumber: popup.windowNumber, context: nil, eventNumber: 0,
                    trackingNumber: 0, userData: nil))
                rows[2].mouseEntered(with: hover)
                #expect(rows[2].hovered && !popup.keyboard)
                try capture(menu, "hover")
                rows[2].mouseExited(with: hover)
                @MainActor func key(_ code: UInt16, _ text: String) throws {
                    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: 2, windowNumber: panel.windowNumber, context: nil, characters: text,
                        charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
                    picker.keyDown(with: event)
                }
                try key(126, "\u{f700}")
                #expect(popup.keyboard && popup.highlightedID == AnyHashable(Optional(model.id)))
                #expect(picker.accessibilityValue() as? String == prompt)
                try capture(menu, "keyboard")
                try key(36, "\r")
                try await settle()
                #expect(trigger(in: host)?.accessibilityValue() as? String == model.name)
                #expect(workspace.state.settings.defaultModelID == nil)
                try capture(host, "draft")
                if language == .english {
                    panel.orderBack(nil)
                    try await settle()
                    let anchor = try #require(trigger(in: host))
                    try await checkPreference(panel, below: anchor, workspace: workspace)
                    try capture(host, "preference")
                }
            }
        }
    }

    // The pencil is in the next row, after a shared 22 pt separator.
    private func checkPreference(_ panel: Panel, below picker: NSView, workspace: Workspace) async throws {
        let box = picker.convert(picker.bounds, to: nil)
        let point = NSPoint(x: panel.contentLayoutRect.maxX - DesktopSurface.pageInset - 14,
                            y: box.minY - 22 - 14)
        @MainActor func settle() async throws {
            try await Task.sleep(for: .milliseconds(120))
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        @MainActor func edit() async throws -> NSTextView {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let click = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
                NSApplication.shared.sendEvent(click)
            }
            try await settle()
            return try #require(panel.firstResponder as? NSTextView)
        }
        let editor = try await edit()
        editor.insertText("Local draft", replacementRange: editor.selectedRange())
        try await settle()
        workspace.state.settings.preference = "New peer value"
        try await settle()
        #expect(editor.string == "Local draft")
        let cancel = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        NSApplication.shared.sendEvent(cancel)
        try await settle()
        #expect(!(panel.firstResponder is NSTextView))
        let reopened = try await edit()
        #expect(reopened.string == "New peer value")
    }
}
#endif
