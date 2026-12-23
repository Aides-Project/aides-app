#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentLogPanelTests {
    /// Never order a test window onto the desktop or press Copy on a live pasteboard.
    private final class Window: NSWindow {
        var exposed = false {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }
        override var isVisible: Bool { exposed }
        override var occlusionState: NSWindow.OcclusionState { exposed ? [.visible] : [] }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LOG_CAPTURE"] != nil &&
                       ProcessInfo.processInfo.environment["AIDES_LOG_PACKAGE"] != nil))
    func nativeControlsAndVisibility() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_LOG_PACKAGE"])
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_LOG_CAPTURE"]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "aides.test.logs." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: settings)
        try await DesktopLocalization.$shared.withValue(localization) {
            for tag in ["en","zh-Hans"] {
                let dark = tag == "zh-Hans"
                localization.language = dark ? .simplifiedChinese : .english
                for kind in ["view","widget"] {
                    let fixture = LogFixture()
                    fixture.kind = kind
                    if fixture.widget { fixture.window = 35 }
                    try fixture.load(path)
                    fixture.client.componentPreferences = [tag]
                    await fixture.client.refresh()
                    var page = 0
                    fixture.reply = { body in
                        switch body["operation"] {
                        case .string("list"): return LogFixture.list
                        case .string("page"):
                            defer { page += 1 }
                            return LogFixture.batch(1 + page * 20, count: 20, partial: page == 0)
                        case .string("summary"): return LogFixture.ok(.object(["items": .array([.object([
                            "errors": .number(2), "asOf": .string("2026-12-01T00:00:00Z")
                        ])])]))
                        default: throw ServerError.invalidResponse
                        }
                    }
                    let workspace = Workspace(preview: true)
                    workspace.deviceID = UUID()
                    workspace.files.board.host = workspace.deviceID
                    let reader = ComponentLogReader()
                    let title = try #require(fixture.tables[tag]?[fixture.widget ? "widget.errors.name" : "view.viewer.name"]?.stringValue)
                    let panel = ComponentLogPanel(workspace: workspace, client: fixture.client,
                        binding: fixture.binding, alias: title, navigate: { _ in false }, reader: reader)
                    let size = NSRect(x: 0, y: 0, width: fixture.widget ? 314 : dark ? 365 : 680,
                        height: fixture.widget ? 280 : 840)
                    let type = DesktopTypography(ui: dark ? 18 : 14, code: dark ? 18 : 13)
                    let palette = DesktopPalette(accent: dark ? .init(0.55,0.55,0.55) : .init(0.96,0.73,0), dark: dark)
                    var scroll: ScrollViewProxy?
                    let root = ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 0) {
                                panel.padding(16).id("panel")
                                Color.clear.frame(height: size.height).id("below")
                            }
                        }.onAppear { scroll = proxy }
                    }.frame(width: size.width, height: size.height)
                        .environment(\.desktopTypography, type).environment(\.desktopAccent, DesktopAccent(palette.accent.color))
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .font(type.uiFont(.body)).background(palette.surface.color)
                    let view = NSHostingView(rootView: root)
                    let window = Window(contentRect: size, styleMask: .borderless, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    @MainActor func settle() async throws {
                        view.layoutSubtreeIfNeeded()
                        try await Task.sleep(for: .milliseconds(350))
                        view.layoutSubtreeIfNeeded()
                    }
                    @MainActor func capture(_ name: String) throws {
                        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                        view.cacheDisplay(in: view.bounds, to: image)
                        let bytes = try #require(image.representation(using: .png, properties: [:]))
                        try bytes.write(to: output.appending(path: name + "-" + tag + ".png"))
                    }
                    try await settle()
                    #expect(fixture.requests.isEmpty)
                    window.exposed = true
                    try await settle()
                    try #require(fixture.requests.count == 1)
                    if fixture.widget {
                        #expect(reader.summary != nil && fixture.requests[0]["input"]?["window"] == .number(35))
                        try capture("widget")
                    } else {
                        try #require(reader.files.count == 1 && reader.selected == nil)
                        reader.selected = reader.files[0].id
                        try await settle()
                        #expect(page == 0)
                        try capture("selection")
                        reader.start(.first)
                        try await settle()
                        #expect(reader.loaded && reader.rows.first?.line == 1)
                        try capture("first")
                        reader.start(.next)
                        try await settle()
                        #expect(reader.rows.first?.line == 21)
                        reader.start(.tail)
                        try await settle()
                        #expect(reader.following && reader.rows.first?.line == 41)
                        try await Task.sleep(for: .milliseconds(2100))
                        try #require(page == 4)
                        try capture("tail")
                        reader.pause()
                        try await settle()
                        #expect(reader.paused)
                        try capture("paused")
                        reader.start(.resume)
                        try await settle()
                        reader.pause()
                        try await settle()
                        #expect(reader.paused && page == 5)
                        reader.start(.resume)
                        try await settle()
                        #expect(page == 6)
                    }
                    window.exposed = false
                    try await settle()
                    let count = fixture.requests.count
                    #expect(reader.summary == nil && reader.rows.isEmpty && reader.files.isEmpty && reader.session == nil)
                    try await Task.sleep(for: .milliseconds(2100))
                    #expect(fixture.requests.count == count)
                    window.exposed = true
                    try await settle()
                    #expect(fixture.requests.count == count + 1 && !reader.following && reader.rows.isEmpty)
                    let proxy = try #require(scroll)
                    proxy.scrollTo("below", anchor: .top)
                    try await settle()
                    #expect(reader.session == nil && reader.files.isEmpty && reader.summary == nil)
                    proxy.scrollTo("panel", anchor: .top)
                    try await settle()
                    #expect(fixture.requests.count == count + 2 && !reader.following && reader.rows.isEmpty)
                    workspace.files.board.host = UUID()
                    try await settle()
                    #expect(reader.session == nil && reader.files.isEmpty && reader.summary == nil)
                    #expect(fixture.requests.count == count + 2)
                }
            }
        }
    }
}
#endif
