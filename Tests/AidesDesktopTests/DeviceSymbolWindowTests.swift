#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DeviceSymbolWindowTests {
    @Test func hostAndTargetsKeepTheirIdentitiesAcrossRoleChanges() throws {
        let workspace = Workspace(preview: true)
        workspace.previewConnection(.init(mode: .remote("https://test.example.invalid")))
        let studio = PairedDevice(name: "Mac mini"), mini = PairedDevice(name: "Mac mini")
        let old = PairedDevice(name: "Mac Studio")
        workspace.state.devices = [mini, old, studio]
        workspace.files.board.profiles = [
            .init(studio.id, alias: "", description: .init(family: .studio)),
            .init(mini.id, alias: "", now: .distantPast, description: .init(family: .mini)),
            .init(old.id, alias: "")
        ]
        workspace.files.board.host = studio.id
        #expect(SettingsPane.server.navigationIcon(in: workspace) == "macstudio")
        #expect(SettingsPane.devices.navigationIcon(in: workspace) == "desktopcomputer.and.macbook")
        #expect(NSImage(systemSymbolName: SettingsPane.devices.icon, accessibilityDescription: nil) != nil)
        #expect(workspace.presence(of: mini.id) == .offline)
        let options = workspace.deviceTargetOptions("Automatic")
        #expect(options.map(\.value) == [nil, mini.id, old.id, studio.id])
        #expect(options.map(\.systemImage) == [nil, "macmini", "desktopcomputer", "macstudio"])
        #expect(options[1].title != options[3].title)

        let monitor = SystemSelection(device: studio.id, grant: UUID(), cloud: false)
        let offline = SystemSelection(device: mini.id, grant: UUID(), cloud: false)
        let choices = ComponentSystemPicker.options(choices: [monitor], target: offline,
            symbol: { workspace.deviceSymbol($0) }, label: { workspace.deviceLabel($0) })
        #expect(choices.map(\.systemImage) == [nil, "macmini", "macstudio"])
        #expect(choices.map(\.disabled) == [false, true, false])

        workspace.files.board.host = mini.id
        workspace.files.board.aliases = [.init(studio.id, value: "MacBook")]
        #expect(SettingsPane.server.navigationIcon(in: workspace) == "macmini")
        #expect(workspace.deviceTargetOptions("Automatic").map(\.systemImage) == options.map(\.systemImage))
        workspace.files.board = DeviceBoard()
        #expect(SettingsPane.server.navigationIcon(in: workspace) == "server.rack")
        #expect(workspace.serverDeviceSymbol == DeviceSymbol.generic)
        #expect(workspace.deviceTargetOptions("Automatic").dropFirst().allSatisfy { $0.systemImage == DeviceSymbol.generic })
    }

    @Test func locationSectionsUseTheOwnerNotTheCurrentHost() throws {
        let workspace = Workspace(preview: true)
        let mini = PairedDevice(name: "Desk"), book = PairedDevice(name: "Desk")
        workspace.state.devices = [mini, book]
        workspace.files.board.host = mini.id
        workspace.files.board.profiles = [
            .init(mini.id, alias: "", description: .init(family: .mini)),
            .init(book.id, alias: "", description: .init(family: .book))
        ]
        func location(_ provider: FileLocationProvider, _ device: UUID?) -> FileLocation {
            .init(reference: .init(workspace: UUID(), area: UUID(), page: UUID(), binding: UUID(), revision: "1"),
                  provider: provider, name: "Files", device: device, root: "Samples", status: .available, actions: [.browse])
        }
        let groups = LocationSection.sections([location(.host, mini.id), location(.apple, book.id),
                                               location(.dropbox, nil)], workspace: workspace)
        #expect(groups.count == 3)
        #expect(groups.first { $0.id.provider == .apple }?.symbol == "macbook")
        #expect(groups.first { $0.id.provider == .host }?.symbol == "macmini")
        #expect(groups.first { $0.id.provider == .dropbox }?.symbol == "cloud")
    }

    @Test func updatesFollowTheInstallationHostNotTheSessionDevice() throws {
        let workspace = Workspace(preview: true)
        workspace.previewConnection(.init(mode: .remote("https://test.example.invalid")))
        let client = PairedDevice(name: "Desk"), server = PairedDevice(name: "Desk")
        workspace.state.devices = [client, server]
        workspace.deviceID = client.id
        workspace.previewDeviceDescription = .init(family: .book)
        workspace.files.board.host = server.id
        workspace.files.board.profiles = [.init(server.id, alias: "", description: .init(family: .studio))]
        let session = try #require(ComponentUpdateHost.current(workspace))
        #expect(session.device == client.id)
        let panel = DesktopUpdateView(host: session, updates: DesktopUpdates(), workspace: workspace) {
            Issue.record("Rendering the target must not initiate an update")
        }
        #expect(workspace.deviceSymbol(client.id) == "macbook")
        #expect(panel.targetSymbol == "macstudio")
        workspace.files.board.profiles[0].description = .init(family: .mini)
        #expect(panel.targetSymbol == "macmini")
        workspace.files.board = DeviceBoard()
        #expect(panel.targetSymbol == DeviceSymbol.generic)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DEVICE_SYMBOL_SCREENS"] != nil))
    func serverAndDeviceRowsInHiddenWindows() async throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_DEVICE_SYMBOL_SCREENS"])
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "aides.device.symbols." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        try await DesktopLocalization.$shared.withValue(localization) {
            for dark in [false, true] {
                localization.language = dark ? .simplifiedChinese : .english
                let workspace = Workspace(preview: true)
                workspace.previewConnection(.init(mode: .remote("https://test.example.invalid")))
                let desk = PairedDevice(name: "Desk"), other = PairedDevice(name: "Desk")
                let portable = PairedDevice(name: "Travel")
                workspace.state.devices = [desk, other, portable]
                workspace.files.board.aliases = workspace.state.devices.map { .init($0.id, value: "") }
                workspace.files.board.profiles = [
                    .init(portable.id, alias: "", description: .init(family: .book)),
                    .init(other.id, alias: "", description: .init(family: .mini)),
                    .init(desk.id, alias: "", description: .init(family: .studio))
                ]
                for (host, peer, symbol) in [(desk, portable, "macstudio"), (other, desk, "macmini")] {
                    workspace.deviceID = peer.id
                    workspace.previewDeviceDescription = workspace.files.board.uniqueProfile(peer.id)?.description
                    workspace.files.board.host = host.id
                    for i in workspace.files.board.profiles.indices {
                        let id = workspace.files.board.profiles[i].id
                        workspace.files.board.profiles[i].lastSeen = id == host.id || id == peer.id ? .now : .distantPast
                    }
                    #expect(workspace.serverDeviceSymbol == symbol)
                    #expect(workspace.deviceSymbol(peer.id) == (peer.id == desk.id ? "macstudio" : "macbook"))
                    let stem = (dark ? "zh-" : "en-") + symbol
                    for devices in [false, true] {
                        let name = stem + (devices ? "-devices" : "-server")
                        let panel = ServerDeviceSettingsView(workspace: workspace, devicesOnly: devices)
                        let size = CGSize(width: dark ? 390 : 630, height: devices ? 900 : 400)
                        try await render(panel, dark: dark, size: size, to: directory.appending(path: name + ".png"))
                    }
                    let client = ComponentClient(area: nil) { _ in throw URLError(.notConnectedToInternet) }
                    let center = CenterModel(workspace: workspace, client: client)
                    let sidebar = CenterSidebar(width: 240, focusToken: 0, closeOverlay: {}, escape: {})
                        .environment(center)
                    try await render(sidebar, dark: dark, size: CGSize(width: 240, height: 540),
                                     to: directory.appending(path: stem + "-center.png"))
                }
            }
        }
    }

    private func render(_ panel: some View, dark: Bool, size: CGSize, to output: URL) async throws {
        let type = DesktopTypography(ui: dark ? 18 : 14)
        let content = panel.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .buttonStyle(.desktopFlat)
            .desktopColors()
            .font(type.uiFont(.body))
            .environment(\.desktopTypography, type)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.locale, L10n.locale)
        let view = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        view.layoutSubtreeIfNeeded()
        #expect(!window.isVisible)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let png = try #require(image.representation(using: .png, properties: [:]))
        try png.write(to: output, options: .withoutOverwriting)
    }
}
#endif
