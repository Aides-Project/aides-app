#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AppleSourcePickerTests {
    private let connector: ComponentJSON = .object(["operations": .array([
        .object(["id": .string("list"), "execution": .object(["capability": .string("apple")]),
                 "availability": .array([.string("agent"), .string("view")])]),
        .object(["id": .string("local")])
    ])])

    private func draft(_ target: UUID) -> BindingDraft {
        BindingDraft(existing: .object([
            "kind": .string("connector"), "operations": .array([.string("list"), .string("local")]),
            "enabled": .bool(true), "eligible": .bool(true), "resources": .array([.string("apple"), .string("local")]),
            "apple": .object(["profile": .string("apple.calendar"), "device": .string(target.uuidString),
                              "label": .string("Workshop"), "cloud": .bool(false)])
        ]))
    }

    @Test func editingCannotReuseASelectionForAnotherDeviceOrBroaderCloudAccess() {
        let target = UUID()
        var draft = draft(target)
        #expect(draft.appleTarget == target)
        #expect(!draft.canSaveAppleSource(connector))
        let ticket = AppleSourceTicket(id: UUID().uuidString, target: target, scope: AppleSourceScope.project(draft.value),
                                       workspace: UUID().uuidString, label: "Demo")
        draft.appleTicket = ticket
        #expect(draft.canSaveAppleSource(connector))
        let payload = draft.appleSubmission(draft.value, connector: connector)
        #expect(payload["apple"] == nil && payload["appleTicket"] == .string(ticket.id))
        draft.appleTarget = UUID()
        #expect(!draft.canSaveAppleSource(connector))
        draft.appleTarget = target
        draft.value = draft.value.updating("appleCloud", .bool(true))
        #expect(!draft.canSaveAppleSource(connector))
        draft.revokeAppleSource(connector)
        #expect(draft.canSaveAppleSource(connector))
        #expect(draft.value.strings("operations") == ["local"])
        #expect(draft.value.strings("resources") == ["local"])
        #expect(draft.appleTicket == nil && draft.appleTarget == nil)
    }

    @Test func targetSessionPermissionAndActionsAreIndependent() {
        func problem(_ session: AppleSession, _ access: AppleAccess, _ actions: [String] = ["list"]) -> AppleFailure? {
            let device = AppleDeviceStatus(device: UUID(), capabilities: .init(os: "Fixture", version: "0.8.1",
                session: session, services: [.init(profile: "apple.calendar", access: access, operations: actions)]))
            return AppleSourceAvailability.problem(device, profile: "apple.calendar", actions: ["list"], local: false)
        }
        #expect(problem(.interactive, .authorized) == nil)
        #expect(problem(.interactive, .notDetermined) == nil)
        #expect(problem(.interactive, .unavailable) == .unavailable)
        #expect(problem(.interactive, .denied) == .unauthorized)
        #expect(problem(.interactive, .restricted) == .unauthorized)
        #expect(problem(.interactive, .limited, ["create"]) == .unsupported)
        #expect(problem(.locked, .authorized) == .locked)
        #expect(problem(.headless, .authorized) == .headless)
        #expect(AppleSourceAvailability.problem(nil, profile: "apple.calendar", actions: ["list"], local: false) == .offline)
    }

    @Test func allAppleOperationsAndServicesHaveNativeLabels() throws {
        let suite = "apple-sources-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let strings = DesktopLocalization(preferences: prefs)
        DesktopLocalization.$shared.withValue(strings) {
            strings.language = .english
            let english = AppleRoute.all.map { (AppleSourceCopy.title($0.profile), AppleSourceCopy.operation($0.operation)) }
            strings.language = .simplifiedChinese
            for (route, names) in zip(AppleRoute.all, english) {
                #expect(AppleSourceCopy.title(route.profile) != names.0 && names.0 != "Unavailable")
                #expect(AppleSourceCopy.operation(route.operation) != names.1 && names.1 != "Unavailable")
            }
            #expect(AppleSourceAvailability.message(.locked) == "请解锁选定的 Mac，然后刷新。")
            #expect(AppleSourceCopy.title("apple.calendar") == "日历")
        }
    }

    @MainActor @Observable fileprivate final class Editor {
        var draft: BindingDraft
        init(_ value: BindingDraft) { draft = value }
    }

    /// Only offscreen fixtures. No workspace connection, credentials, TCC or global events.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_APPLE_SOURCE_WINDOWS"] != nil))
    func nativeNarrowSourceForm() async throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_APPLE_SOURCE_WINDOWS"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "apple-source-ui-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let strings = DesktopLocalization(preferences: prefs)
        let workspace = Workspace(preview: true)
        let owner = PairedDevice(name: "Studio"), peer = PairedDevice(name: "Laptop")
        workspace.state.devices = [owner, peer]
        workspace.deviceID = peer.id
        workspace.files.board.host = owner.id
        let id = UUID()
        let client = ComponentClient(area: UUID()) { payload in
            try #require(payload["action"] == .string("catalog"))
            return .object(["revision": .number(0), "workspaceID": .string(id.uuidString), "installations": .array([])])
        }
        await client.refresh()
        try await DesktopLocalization.$shared.withValue(strings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                strings.language = language
                let dark = language == .simplifiedChinese
                let editor = Editor(draft(owner.id))
                let form = Form {
                    AppleSourcePicker(workspace: workspace, client: client, revision: 0, installation: .object([:]),
                        connector: connector, profile: "apple.calendar",
                        draft: Binding(get: { editor.draft }, set: { editor.draft = $0 }), discoverDevices: { _, requested in
                            try #require(requested == id)
                            return [.init(device: owner.id, capabilities: .init(os: "macOS", version: "0.8.1",
                                session: .interactive, services: [.init(profile: "apple.calendar",
                                    access: dark ? .denied : .authorized, operations: ["list"])]))]
                        })
                }.formStyle(.grouped)
                let size = CGSize(width: 400, height: 760)
                let type = DesktopTypography(ui: 20)
                let root = form.frame(width: size.width, height: size.height)
                    .background(Color(nsColor: .windowBackgroundColor)).font(type.uiFont(.body))
                    .environment(\.desktopTypography, type).environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.locale, Locale(identifier: language.rawValue))
                let view = NSHostingView(rootView: root)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: .titled, backing: .buffered, defer: false)
                window.ignoresMouseEvents = true
                window.alphaValue = 0
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = view
                defer { window.close() }
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(500))
                view.layoutSubtreeIfNeeded()
                #expect(!window.isVisible && view.bounds.size == size)
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let png = try #require(image.representation(using: .png, properties: [:]))
                try png.write(to: directory.appending(path: "P12-" + language.rawValue + ".png"))
                @MainActor func findSwitch(_ view: NSView) -> NSSwitch? {
                    if let toggle = view as? NSSwitch { return toggle }
                    for child in view.subviews {
                        if let result = findSwitch(child) { return result }
                    }
                    return nil
                }
                let toggle = try #require(findSwitch(view))
                #expect(toggle.isAccessibilityElement() && toggle.accessibilitySubrole() == .switch && toggle.state == .off)
                _ = toggle.accessibilityPerformPress()
                try await Task.sleep(for: .milliseconds(120))
                #expect(editor.draft.value.flag("appleCloud"))
            }
        }
    }
}
#endif
