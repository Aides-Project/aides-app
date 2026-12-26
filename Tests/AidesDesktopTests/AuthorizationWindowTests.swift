#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Only operate our own offscreen window, never the workspace or OS event queue.
@MainActor
struct AuthorizationWindowTests {
    @MainActor @Observable fileprivate final class Mail {
        var account = ComponentAccountDraft(method: "appPassword")
        var input = ""
    }

    private func children<T: NSView>(_ type: T.Type, in parent: NSView) -> [T] {
        parent.subviews.flatMap { view in
            if let child = view as? T { return [child] }
            return children(type, in: view)
        }
    }

    private func settle(_ view: NSView) async throws {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        view.layoutSubtreeIfNeeded()
    }

    // Locked values have no AppKit field. Find the real edit button in our
    // own accessibility tree, then obtain the new editor after each press.
    private func pencil(_ label: String, in view: NSView) throws -> AnyObject {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
        let window = try #require(view.window)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        let action = DesktopLocalization.shared.language.resolved == .simplifiedChinese ? "编辑" + label : "Edit " + label
        var nodes = [view as AnyObject]
        var seen = Set<ObjectIdentifier>()
        while let node = nodes.popLast(), seen.count < 800 {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if node.accessibilityLabel?() == action || node.accessibilityTitle?() == action { return node }
            nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        Issue.record("Missing edit button for \(label)")
        throw ServerError.invalidResponse
    }

    private func unlock(_ label: String, in view: NSView) async throws -> NSTextField {
        let button = try pencil(label, in: view)
        try #require(button.isAccessibilityEnabled?() == true)
        _ = button.accessibilityPerformPress?()
        try await settle(view)
        let fields = children(NSTextField.self, in: view).filter(\.isEditable)
        try #require(fields.count == 1)
        let field = try #require(fields.first)
        try #require(view.window?.makeFirstResponder(field) == true)
        return field
    }

    private func capture(_ name: String, _ view: NSView) throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_AUTHORIZATION_WINDOWS"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let png = try #require(image.representation(using: .png, properties: [:]))
        try png.write(to: directory.appending(path: name + ".png"))
    }

    private func mount(_ body: some View, size: CGSize, language: AppLanguage, dark: Bool) async throws -> NSWindow {
        // A SwiftPM test host does not always start AppKit's accessibility
        // server. Activate only this process's tree before mounting the panel.
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let type = DesktopTypography(ui: 20)
        let theme: DesktopTheme = dark ? .study : .sunlitIsle
        let palette = theme.palette(dark: dark)
        let root = body.frame(width: size.width, height: size.height)
            .background(palette.surface.color)
            .foregroundStyle(palette.text.color)
            .buttonStyle(.desktopFlat)
            .environment(\.desktopAccent, DesktopAccent(theme: theme))
            .font(type.uiFont(.body))
            .environment(\.desktopTypography, type)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.locale, Locale(identifier: language.rawValue))
        let view = NSHostingView(rootView: root)
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = view
        try await settle(view)
        #expect(!window.isVisible && view.bounds.size == size)
        return window
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AUTHORIZATION_WINDOWS"] != nil))
    func mailKeyboardAndPermissionSwitches() async throws {
        let suite = "authorization-mail-window-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                let mail = Mail()
                let form = Form {
                    ComponentMailForm(profile: .icloudsmtp, replacing: nil,
                        draft: Binding(get: { mail.account }, set: { mail.account = $0 }),
                        secret: Binding(get: { mail.input }, set: { mail.input = $0 }), offered: [])
                }.formStyle(.desktopSettings)
                let window = try await mount(form, size: CGSize(width: 410, height: 925),
                                             language: language, dark: language == .english)
                defer { window.close() }
                let view = try #require(window.contentView)
                window.orderBack(nil)
                try await settle(view)
                let password = L10n.text("App-specific password")
                #expect(children(NSTextField.self, in: view).allSatisfy { !$0.isEditable })
                #expect(try pencil(password, in: view).isAccessibilityEnabled?() == false)
                try capture("mail-" + language.rawValue, view)
                let switches = children(NSSwitch.self, in: view)
                try #require(switches.count == 3)
                for toggle in switches {
                    try #require(toggle.isAccessibilityElement() && toggle.accessibilitySubrole() == .switch && toggle.state == .off)
                    _ = toggle.accessibilityPerformPress()
                    try await settle(view)
                }
                #expect(Set(mail.account.scopes) == Set(ComponentMailProfile.icloudsmtp.permissions))
                #expect(switches.allSatisfy { $0.state == .on })

                let name = try await unlock(L10n.text("Account name"), in: view)
                let editor = try #require(name.currentEditor() as? NSTextView)
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
                editor.keyDown(with: event)
                try await settle(view)
                #expect(mail.account.name == "x")
                editor.insertTab(nil)
                try await settle(view)
                // With keyboard navigation off AppKit may cycle to the sole
                // editable field. Tab must never unlock a different row.
                #expect(children(NSTextField.self, in: view).allSatisfy { !$0.isEditable || $0 === name })
                window.makeFirstResponder(nil)
                try await settle(view)
                let address = L10n.text("Full sender address")
                let senderField = try await unlock(address, in: view)
                let sender = try #require(senderField.currentEditor() as? NSTextView)
                sender.insertText("demo@icloud.com", replacementRange: NSRange(location:0,length:0))
                try await settle(view)
                try #require(mail.account.subject == "demo@icloud.com")
                sender.insertBacktab(nil)
                try await settle(view)
                #expect(children(NSTextField.self, in: view).allSatisfy { !$0.isEditable || $0 === senderField })
                window.makeFirstResponder(nil)
                try await settle(view)
                let passwordField = try await unlock(password, in: view)
                let secure = try #require(passwordField as? NSSecureTextField)
                mail.input = "fixture-password"
                try await settle(view)
                #expect(secure.stringValue.count == mail.input.count)
                #expect(secure.accessibilityValue() != mail.input)
                window.makeFirstResponder(nil)
                try await settle(view)
                #expect(children(NSSecureTextField.self, in: view).isEmpty)
                let updated = try await unlock(address, in: view)
                let next = try #require(updated.currentEditor() as? NSTextView)
                next.selectAll(nil)
                next.keyDown(with: event)
                try await settle(view)
                #expect(mail.account.subject == "x" && mail.input.isEmpty)
                #expect(try pencil(password, in: view).isAccessibilityEnabled?() == false)
                #expect(window.alphaValue == 0 && window.ignoresMouseEvents)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AUTHORIZATION_WINDOWS"] != nil))
    func manualPasswordRequiresAValidDestination() async throws {
        let suite = "authorization-manual-window-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                for profile in [ComponentMailProfile.imap, .smtp, nil] {
                    let mail = Mail()
                    let name = profile?.rawValue ?? "webdav"
                    mail.account.subject = "demo@example.test"
                    mail.account.scopeText = profile == nil ? "dav.list" : profile == .imap ? "mail.list" : "mail.send"
                    mail.account.mailServer = .init(host:"192.0.2.8", port:profile == .imap ? "993" : "587",
                                                   startTLS:profile == .smtp)
                    mail.account.endpoint = "https://192.0.2.8/Reports/"
                    let draft = Binding(get: { mail.account }, set: { mail.account = $0 })
                    let secret = Binding(get: { mail.input }, set: { mail.input = $0 })
                    let form = Form {
                        if let profile {
                            ComponentMailForm(profile:profile, replacing:nil, draft:draft, secret:secret, offered:[])
                        } else {
                            ComponentStorageForm(profile:.webdav, replacing:nil, oauthScopes:[], draft:draft, secret:secret)
                        }
                    }.formStyle(.desktopSettings)
                    let window = try await mount(form, size:CGSize(width:540, height:1100),
                                                 language:language, dark:language == .simplifiedChinese)
                    defer { window.close() }
                    let view = try #require(window.contentView)
                    window.orderBack(nil)
                    try await settle(view)
                    let password = L10n.text("App-specific password")
                    #expect(children(NSSecureTextField.self, in: view).isEmpty)
                    #expect(try pencil(password, in: view).isAccessibilityEnabled?() == false)
                    if profile == nil { mail.account.endpoint = "https://files.example.test/Reports/" }
                    else { mail.account.mailServer.host = "mail.example.test" }
                    try await settle(view)
                    try capture(name + "-" + language.rawValue, view)
                    let field = try await unlock(password, in: view)
                    let secure = try #require(field as? NSSecureTextField)
                    mail.input = "x"
                    try await settle(view)
                    #expect(secure.stringValue.count == 1)
                    window.makeFirstResponder(nil)
                    try await settle(view)
                    #expect(children(NSSecureTextField.self, in: view).isEmpty)
                    if profile == nil { mail.account.endpoint = "https://files.example.test/Other/" }
                    else { mail.account.mailServer.host = "another.example.test" }
                    try await settle(view)
                    #expect(mail.input.isEmpty)
                    let reopened = try await unlock(password, in: view)
                    #expect(reopened.stringValue.isEmpty)
                    #expect(window.alphaValue == 0 && window.ignoresMouseEvents)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AUTHORIZATION_WINDOWS"] != nil))
    func pairedModelErrorsRemainReachable() async throws {
        let suite = "authorization-model-window-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: prefs)
        let workspace = Workspace(preview: true)
        workspace.previewConnection(WorkspaceConnection(mode: .remote("https://studio.example.test")))
        let studio = PairedDevice(name: "Studio"), device = PairedDevice(name: "Laptop")
        workspace.state.devices = [studio, device]
        workspace.deviceID = device.id
        workspace.files.board.host = studio.id
        let account = try #require(workspace.state.cloudConnections?.first { $0.method == .chatGPTSubscription })
        try await DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                for failure in [ChatGPTBrowserSignIn.Failure.unsupported, .denied, .expired, .offline] {
                    workspace.cloudError = failure.rawValue
                    let form = CloudProviderModal(workspace: workspace, dialog: .replace(account)) {
                        Issue.record("Error presentation unexpectedly dismissed the modal")
                    }
                    let window = try await mount(form, size: CGSize(width: 410, height: 565),
                                                 language: language, dark: language == .english)
                    defer { window.close() }
                    let view = try #require(window.contentView)
                    #expect(children(NSSecureTextField.self, in: view).isEmpty)
                    let scroll = try #require(children(NSScrollView.self, in: view).first)
                    let document = try #require(scroll.documentView)
                    let end = max(0, document.bounds.height - scroll.contentView.bounds.height)
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: end))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    try await settle(view)
                    #expect(document.visibleRect.maxY >= document.bounds.maxY - 2)
                    try capture("chat-\(failure)-" + language.rawValue, view)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AUTHORIZATION_WINDOWS"] != nil))
    func olderAndOfflineDevicesRemainDistinct() async throws {
        let suite = "authorization-target-window-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: prefs)
        let workspace = Workspace(preview: true)
        workspace.previewConnection(WorkspaceConnection(mode: .remote("https://studio.example.test")))
        let sender = PairedDevice(name: "Laptop"), target = PairedDevice(name: "Desk")
        workspace.state.devices = [sender, target]
        workspace.deviceID = sender.id
        workspace.files.board.host = target.id
        try await DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                for situation in ["old-host", "old-target", "offline"] {
                    var profile = DeviceProfile(target.id, alias: "", enabled: true)
                    if situation != "old-host" { profile.access = DeviceAccess(managed: situation == "offline") }
                    if situation == "offline" { profile.lastSeen = .now.addingTimeInterval(-300) }
                    workspace.files.board.profiles = [.init(sender.id, alias: "Desk", enabled: false), profile]
                    let form = Form {
                        Section { DeviceControls(workspace: workspace, target: target.id) }
                    }.formStyle(.desktopSettings)
                    let window = try await mount(form, size: CGSize(width: 410, height: 550),
                                                 language: language, dark: language == .simplifiedChinese)
                    defer { window.close() }
                    let view = try #require(window.contentView)
                    let controls = children(NSSwitch.self, in: view)
                    if situation == "old-host" {
                        #expect(controls.isEmpty)
                    } else {
                        try #require(controls.count == 2)
                        #expect(controls.allSatisfy { $0.isAccessibilityElement() })
                        #expect(controls.contains { !$0.isEnabled && $0.state == .off })
                        #expect(controls.contains { $0.isEnabled && $0.state == .on })
                    }
                    try capture(situation + "-" + language.rawValue, view)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AUTHORIZATION_WINDOWS"] != nil))
    func revokedDeviceCanFindPairingInstructions() async throws {
        let suite = "authorization-pair-window-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: prefs)
        let workspace = Workspace(preview: true)
        workspace.previewConnection(WorkspaceConnection(mode: .remote("https://studio.example.test")))
        workspace.isConnected = false
        workspace.connectionError = ConnectionChangeError.authorizationRevoked(local: false).localizedDescription
        try await DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                let form = ServerDeviceSettingsView(workspace: workspace)
                let window = try await mount(form, size: CGSize(width: 410, height: 710),
                                             language: language, dark: language == .english)
                defer { window.close() }
                let view = try #require(window.contentView)
                #expect(children(NSSecureTextField.self, in: view).isEmpty && workspace.newInvite == nil)
                try capture("revoked-" + language.rawValue, view)
            }
        }
    }
}
#endif
