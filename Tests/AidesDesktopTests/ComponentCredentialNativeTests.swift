#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ComponentCredentialNativeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CREDENTIAL_EVIDENCE"] != nil))
    func manualAccountControls() async throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_CREDENTIAL_EVIDENCE"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "aides.accounts." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: prefs)
        let workspace = Workspace()
        let identity = UUID(), host = UUID(), peer = UUID()
        workspace.deviceID = peer
        workspace.files.board.host = host
        workspace.files.board.profiles = [.init(host, alias: "Studio", enabled: false),
                                          .init(peer, alias: "MacBook", enabled: false)]
        let item = ComponentJSON.object(["id": .string(UUID().uuidString), "manifest": .object([
            "id": .string("github"), "name": .string("GitHub"), "version": .string("1.0.0")])])
        let account = ComponentJSON.object(["name": .string("Demo"), "id": .string(UUID().uuidString),
            "entry": .string("repository"), "origin": .string("https://api.github.com"),
            "installation": .string(item.fieldID)])
        let client = ComponentClient(area: nil) { command in
            switch command["action"] {
            case .string("catalog"):
                return .object(["workspaceID": .string(identity.uuidString), "revision": .number(1),
                                "installations": .array([item]), "connections": .array([account])])
            case .string("accountStatus"): return .object(["status": .string("connected"), "canRotate": .bool(true)])
            default:
                Issue.record("Displaying an account must not probe the provider or change a credential.")
                throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        let review = try await client.accountReview(account, workspace: identity, at: 1)
        try await DesktopLocalization.$shared.withValue(local) {
            for dark in [false, true] {
                local.language = dark ? .simplifiedChinese : .english
                let type = DesktopTypography(ui: dark ? 18 : 14)
                @MainActor func capture(_ name: String, _ body: some View, width: CGFloat, height: CGFloat) async throws {
                    let root = body.frame(width: width, height: height).background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.desktopTypography, type)
                        .environment(\.desktopAccent, DesktopAccent(dark ? .orange : .blue))
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .font(type.uiFont(.body))
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    let view = NSHostingView(rootView: root)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(250))
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let png = try #require(image.representation(using: .png, properties: [:]))
                    try png.write(to: directory.appending(path: name + (dark ? "-zh-dark.png" : "-en-light.png")))
                }
                let panel = Form {
                    Section {
                        Text(verbatim: workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(.secondary)
                        ManagedAccountRow(workspace: workspace, client: client, account: account, revision: 1,
                                          access: .workspace(identity), disconnect: {}, expanded: true)
                    } header: {
                        DesktopSectionHeader(L10n.text("Connected accounts"))
                    }
                }.formStyle(.grouped)
                try await capture("accounts", panel, width: dark ? 396 : 524, height: dark ? 480 : 392)
                try await capture("replace", ReplaceComponentHTTPToken(workspace: workspace, client: client, review: review),
                                  width: 520, height: 460)
            }
        }
    }
}
#endif
