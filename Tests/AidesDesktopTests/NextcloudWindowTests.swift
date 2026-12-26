#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct NextcloudWindowTests {
    @Test func nativeSourceEditorsDoNotStartLoginWithoutConfirmation() async throws {
        let folder = ProcessInfo.processInfo.environment["AIDES_NEXTCLOUD_WINDOWS"].map { URL(fileURLWithPath: $0) }
        let suite = "aides.tests.nextcloud." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        let workspace = Workspace(preview: true)
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        let peer = ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53287"),
                                credential: .init(token: "synthetic", deviceID: UUID()), requests: ConnectionRequests(revoked: {}))
        workspace.previewPeer(peer, cursor: cursor)
        workspace.previewConnection(.init(mode: .local, workspaceID: cursor.workspaceID))
        let device = try #require(workspace.deviceID)
        workspace.files.board.host = device
        workspace.files.board.profiles = [.init(device, alias: "Studio", enabled: false)]
        #expect(workspace.componentAccountChannel == .local)
        let receipt = try JSONDecoder().decode(ComponentJSON.self, from: JSONEncoder().encode(
            WorkspaceAccountDirectory(workspaceID: cursor.workspaceID, revision: 7, accounts: [])))
        try await DesktopLocalization.$shared.withValue(local) {
            for entry in ["nextcloud", "caldav", "carddav"] {
                let source = try #require(ComponentServiceSource.source(entry))
                let label: ComponentJSON = .object(["id": .string(entry), "name": .string("Nextcloud")])
                let op: ComponentJSON = .object(["connection": .string(entry), "execution": .object(["adapter": .string("host")])])
                let item: ComponentJSON = .object(["id": .string(UUID().uuidString),
                    "manifest": .object(["id": .string(source.component), "name": .string(source.component.capitalized),
                                         "version": .string("1.0.0"), "connectors": .array([label])]),
                    "connectors": .object([entry: .object(["operations": .array([op]), "connections": .array([
                        .object(["id": .string(entry), "origin": .string(source.origin)])])])])])
                let scopes = entry == "nextcloud" ? ["dav.list","dav.read","dav.versions"] :
                    entry == "caldav" ? ["cal.read","cal.create","cal.reply"] : ["card.read","card.phone","card.email"]
                for (dark, unavailable) in [(false, false), (true, false), (false, true), (true, true)] {
                    var calls = [String]()
                    let client = ComponentClient(area: nil) { fields in
                        let action = fields["action"]?.stringValue ?? ""
                        calls.append(action)
                        switch action {
                        case "catalog": return .object(["revision": .number(7), "workspaceID": .string(cursor.workspaceID.uuidString),
                                                        "installations": .array([item])])
                        case "revision": return .object(["revision": .number(7), "workspaceAccounts": .bool(true)])
                        case "oauthProfiles":
                            #expect(fields["entry"] == .string(entry))
                            return .object(["clientCallback": .bool(true), "profiles": .array([]),
                                            "manualScopes": .array(unavailable ? [] : scopes.map(ComponentJSON.string))])
                        case "accounts": return receipt
                        default: throw ServerError.invalidResponse
                        }
                    }
                    await client.refresh()
                    calls.removeAll()
                    local.language = dark ? .simplifiedChinese : .english
                    let size = NSSize(width: dark ? 380 : 570, height: 680)
                    let editor = ComponentAccountEditor(workspace: workspace, client: client, revision: 7, item: item,
                                                        entry: label, finish: {})
                    let view = editor.frame(width: size.width, height: size.height)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.desktopTypography, DesktopTypography(ui: dark ? 15 : 13))
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    let hosting = NSHostingView(rootView: view)
                    window.contentView = hosting
                    hosting.layoutSubtreeIfNeeded()
                    for _ in 0..<50 where calls.last != "accounts" { try await Task.sleep(for: .milliseconds(20)) }
                    try await Task.sleep(for: .milliseconds(100))
                    hosting.layoutSubtreeIfNeeded()
                    #expect(calls == ["revision","oauthProfiles","accounts"])
                    if let folder {
                        let image = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                        hosting.cacheDisplay(in: hosting.bounds, to: image)
                        let png = try #require(image.representation(using: .png, properties: [:]))
                        try png.write(to: folder.appending(path: entry + (unavailable ? "-unavailable" : "") + (dark ? "-zh-dark.png" : "-en-light.png")))
                    }
                }
            }
        }
    }
}
#endif
