#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
@MainActor
struct SettingsBackdropTests {
    @MainActor @Observable fileprivate final class Probe {
        let workspace = Workspace(preview: true)
        let updates = DesktopUpdates()
        let library = LocalModelLibrary()
        var departures = [SettingsHistory.Departure]()
        var searches = 0
        var navigations = 0
        var drawer = false
        var choice = false
        var notice: WorkspaceNotice?
        var cancellations = 0
        var decisions = 0
        var history = SettingsHistory(entry: .memory)
        var busy = true
        var draft = "草稿 Draft"
    }

    private struct Fixture: View {
        @Bindable var probe: Probe
        var search = false

        var body: some View {
            let workspace = probe.workspace
            let lease = WorkspaceRouteLease(workspace)
            ZStack {
                Color.gray
                if search {
                    ChatSearchOverlay(workspace: workspace, chat: nil, area: nil, chats: [], scope: "Test",
                                      close: { probe.searches += 1 }, openChat: { _ in probe.navigations += 1 })
                } else {
                    SettingsOverlay(workspace: workspace, updates: probe.updates, pane: .constant(.general),
                                    lease: lease, screen: .init(width: 1200, height: 840),
                                    localModels: probe.library, setupDeparture: .constant(nil)) {
                        probe.departures.append($0)
                    }
                }
            }
            .sheet(isPresented: $probe.choice) {
                let identity = WorkspaceIdentity(id: UUID(), path: "/Fixture", volume: 1, directory: 2, database: 3)
                let saved = SavedWorkspace(identity: identity, name: "Studio", owner: "Test", lastUsed: .now)
                WorkspaceChoiceView(item: saved, target: "https://example.test") { result in
                    if result == nil { probe.cancellations += 1 } else { probe.decisions += 1 }
                    probe.choice = false
                }
                .frame(width: 500, height: 360)
                .background(Color(nsColor: .windowBackgroundColor))
            }
            .sheet(item: $probe.notice) {
                WorkspaceInformationSheet(message: $0.message)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
    }

    private func present(_ content: some View, width: CGFloat = 960, height: CGFloat = 680) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 40, y: 70, width: width, height: height),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: content.frame(width: width, height: height))
        window.orderBack(nil)
        return window
    }

    private func send(_ type: NSEvent.EventType, _ point: CGPoint, in window: NSWindow) throws {
        let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        NSApp.sendEvent(event)
    }

    private func click(_ point: CGPoint, in window: NSWindow) throws {
        try send(.leftMouseDown, point, in: window)
        try send(.leftMouseUp, point, in: window)
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(480)) }

    private func capture(_ window: NSWindow, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_SETTINGS_BACKDROP_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: directory.appendingPathComponent(name + ".png"))
    }

    @Test func settingsAndSearchRespectCardBoundsAndFourEdges() async throws {
        for search in [false, true] {
            let probe = Probe()
            let window = present(Fixture(probe: probe, search: search))
            defer { window.close() }
            try await settle()
            try capture(window, search ? "search" : "settings")
            try click(.init(x: 480, y: 260), in: window)
            // The search card is offset upwards. Its top interior must
            // still count as content even above the unshifted frame.
            if search { try click(.init(x: 380, y: 616), in: window) }
            #expect(probe.departures.isEmpty && probe.searches == 0)
            for edge in [CGPoint(x: 5, y: 330), .init(x: 955, y: 330), .init(x: 480, y: 5), .init(x: 480, y: 675)] {
                try click(edge, in: window)
            }
            #expect(probe.departures == (search ? [] : [.close, .close, .close, .close]))
            #expect(probe.searches == (search ? 4 : 0))
            #expect(probe.navigations == 0)
        }
    }

    @Test func narrowDarkChineseSearchAndSettingsKeepInteriorClicks() async throws {
        let domain = "settings-backdrop-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        let localization = DesktopLocalization(preferences: prefs)
        localization.language = .simplifiedChinese
        try await DesktopLocalization.$shared.withValue(localization) {
            for search in [false, true] {
                let probe = Probe()
                let view = Fixture(probe: probe, search: search)
                    .defaultAppStorage(prefs)
                    .desktopColors()
                    .environment(\.desktopTypography, DesktopTypography(ui: 20))
                    .environment(\.colorScheme, .dark)
                    .environment(\.locale, L10n.locale)
                let window = present(view, width: 422, height: 500)
                defer { window.close() }
                try await settle()
                try capture(window, search ? "search-narrow-zh" : "settings-narrow-zh")
                try click(.init(x: 190, y: 110), in: window)
                #expect(probe.departures.isEmpty && probe.searches == 0)
                try click(.init(x: 4, y: 180), in: window)
                #expect(probe.departures == (search ? [] : [.close]))
                #expect(probe.searches == (search ? 1 : 0))
                #expect(probe.navigations == 0)
            }
        }
    }

    @Test func replacingDeviceBetweenDownAndUpCannotCloseSettings() async throws {
        let probe = Probe()
        let window = present(Fixture(probe: probe))
        defer { window.close() }
        try await settle()
        let edge = CGPoint(x: 5, y: 180)
        try send(.leftMouseDown, edge, in: window)
        probe.workspace.deviceID = UUID()
        try await settle()
        try send(.leftMouseUp, edge, in: window)
        #expect(probe.departures.isEmpty)
        try click(edge, in: window)
        #expect(probe.departures == [.close])
    }

    @Test func compactDrawerOwnsParentMarginsFirst() async throws {
        @Bindable var probe = Probe()
        probe.drawer = true
        let content = ManagementShell(drawer: $probe.drawer, onEscape: {}) { _ in
            Text("Navigation")
        } toolbar: { _ in Text("Toolbar") } content: { _ in Text("Content") }
        .frame(width: 430, height: 400)
        .workspaceBackdrop(lease: WorkspaceRouteLease(probe.workspace)) { probe.departures.append(.close) }
        let window = present(content, width: 490, height: 460)
        defer { window.close() }
        try await settle()
        try capture(window, "drawer")
        try click(.init(x: 80, y: 160), in: window)
        #expect(probe.drawer)
        try click(.init(x: 5, y: 160), in: window)
        try await settle()
        try capture(window, "drawer-dismissed")
        #expect(!probe.drawer && probe.departures.isEmpty)
        try click(.init(x: 5, y: 160), in: window)
        #expect(probe.departures == [.close])
    }

    private struct DraftFixture: View {
        @Bindable var probe: Probe

        var body: some View {
            Text(probe.draft).frame(width: 480, height: 360)
                .preference(key: SettingsDraftKey.self, value: !probe.draft.isEmpty)
                .preference(key: SettingsBusyKey.self, value: probe.busy)
                .workspaceBackdrop(lease: WorkspaceRouteLease(probe.workspace),
                                   disabled: probe.history.blocked || probe.history.pending != nil) {
                    if probe.history.leave(.close, available: { _ in true }) { probe.departures.append(.close) }
                }
                .managementDraftGuard(dirty: $probe.history.dirty, blocked: $probe.history.blocked,
                                      pending: $probe.history.pending) { _ in
                    probe.draft = ""
                    probe.decisions += 1
                }
        }
    }

    @Test func busyThenDirtyDraftRequiresAnExplicitDecision() async throws {
        let probe = Probe()
        let card = DraftFixture(probe: probe)
        let window = present(card)
        defer { window.close() }
        try await settle()
        let edge = CGPoint(x: 6, y: 330)
        try click(edge, in: window)
        #expect(probe.history.pending == nil && probe.departures.isEmpty)
        probe.busy = false
        try await settle()
        try click(edge, in: window)
        try await settle()
        try #require(probe.history.pending == .close)
        let confirmation = try #require(window.attachedSheet)
        try click(edge, in: window)
        try await settle()
        #expect(window.attachedSheet === confirmation)
        #expect(probe.draft == "草稿 Draft" && probe.history.pending == .close)
        #expect(probe.decisions == 0 && probe.departures.isEmpty)
        probe.history.pending = nil
        try await settle()
    }

    @Test func switchReviewAndNoticeOnlyCancelThePresentedSheet() async throws {
        let probe = Probe()
        let window = present(Fixture(probe: probe))
        defer { window.close() }
        try await settle()
        probe.choice = true
        try await settle()
        try capture(try #require(window.attachedSheet), "switch-review")
        try click(.init(x: 5, y: 100), in: window)
        try await settle()
        #expect(!probe.choice && probe.cancellations == 1 && probe.decisions == 0)
        #expect(window.attachedSheet == nil && probe.departures.isEmpty)
        probe.notice = WorkspaceNotice(message: "Review changed / 内容已更新")
        try await settle()
        try capture(try #require(window.attachedSheet), "notice")
        try click(.init(x: 5, y: 100), in: window)
        try await settle()
        #expect(probe.notice == nil && window.attachedSheet == nil)
        #expect(probe.departures.isEmpty && probe.cancellations == 1 && probe.decisions == 0)
    }
}
#endif
