#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run with AIDES_COMPONENT_EVIDENCE (output), AIDES_CENTER_REGISTRY (signed v2 JSON)
/// and optionally AIDES_CENTER_FEED (directory containing en/, zh/, assets/, details/).
/// AIDES_CENTER_SHOTS accepts comma-separated names for quick visual iterations.
@MainActor struct CenterEvidenceTests {
    private struct Scene {
        let name: String
        var page: CenterPage = .discover
        var component: String?
        var tab: CenterTab = .overview
        var language: AppLanguage = .simplifiedChinese
        var width: CGFloat = 1160
        var height: CGFloat = 780
        var dark = false
        var accent: Color = .blue
        var type = DesktopTypography()
        var mode = CenterEvidenceHost.Mode.normal
        var review = false
        var namedHost = false
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CENTER_REGISTRY"] != nil &&
                    ProcessInfo.processInfo.environment["AIDES_COMPONENT_EVIDENCE"] != nil))
    func nativeCenterWindows() async throws {
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: try #require(env["AIDES_COMPONENT_EVIDENCE"]))
        let registry = URL(fileURLWithPath: try #require(env["AIDES_CENTER_REGISTRY"]))
        let feed = env["AIDES_CENTER_FEED"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let selection = Set((env["AIDES_CENTER_SHOTS"] ?? "").split(separator: ",").map(String.init))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "aides.center." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        try await DesktopLocalization.$shared.withValue(local) {
            local.language = .simplifiedChinese
            let reference = try CenterEvidenceHost(snapshot: registry, feed: feed)
            let initial = CenterModel(workspace: reference.workspace, client: reference.client())
            await initial.load()
            try #require(!initial.entries.isEmpty)
            if feed != nil && reference.inValidityWindow {
                #expect(initial.daily.count == 6)
                #expect(initial.topics.count == 3)
                #expect(initial.feature?.fieldID == "weather")
            }
            var scenes = Self.scenes
            if reference.inValidityWindow {
                scenes.append(Scene(name: "history-installed", page: .installed, component: "library", tab: .history))
                scenes.append(Scene(name: "history-available", component: "github", tab: .history, language: .english))
                scenes.append(Scene(name: "art-review", component: "art", language: .english,
                                    width: 688, height: 646, review: true, namedHost: true))
            } else {
                // Expired signed snapshots are still useful to inspect read-only states.
                scenes.removeAll { $0.review || $0.mode == .missingImages }
            }
            for (offset, topic) in initial.topics.enumerated() {
                scenes.append(Scene(name: "topic-\(offset + 1)", page: .topic(topic.fieldID)))
            }
            #expect(selection.isSubset(of: Set(scenes.map(\.name))))
            for scene in scenes where selection.isEmpty || selection.contains(scene.name) {
                // AppKit layout passes can run outside the Swift Testing task.
                // Keep their fallback language process-local and never write a
                // persistent preference. Run evidence in its own test process.
                let defaults = UserDefaults.standard
                let domain = UserDefaults.argumentDomain
                let original = defaults.volatileDomain(forName: domain)
                var options = original
                options["aides.language"] = scene.language.rawValue
                defaults.setVolatileDomain(options, forName: domain)
                defer { defaults.setVolatileDomain(original, forName: domain) }
                local.language = scene.language
                let host = try CenterEvidenceHost(snapshot: registry, feed: feed, mode: scene.mode)
                if scene.namedHost {
                    let remote = PairedDevice(name: "Studio")
                    host.workspace.state.devices = [remote]
                    host.workspace.files.board.host = remote.id
                }
                let client = host.client()
                let output = folder.appending(path: scene.name + ".png")
                let media = scene.mode == .missingImages
                    ? CenterMedia(pipeline: ImagePipeline(store: ImageStore(directory: nil)), useSeed: false)
                    : CenterMedia()
                let model = CenterModel(workspace: host.workspace, client: client, media: media)
                await model.load()
                if scene.mode == .missingImages { media.resumeLayout() }
                if scene.review {
                    let item = try #require(model.entries.first { $0.shortID == (scene.component ?? "weather") })
                    var target: OfficialInstallRequest?
                    model.presentReview = { target = $0 }
                    model.action(item)
                    let review = OfficialInstallSheet(workspace: host.workspace, target: try #require(target),
                                                      client: host.client()) { _ in Issue.record("Unexpected navigation") }
                    try await render(review.environment(model.media), scene: scene, to: output)
                    continue
                }
                if scene.page != .discover { model.navigate(scene.page) }
                if let id = scene.component {
                    let item = try #require(model.entries.first { $0.shortID == id })
                    model.open(item, tab: scene.tab)
                    if scene.tab == .history {
                        let entry = try #require(item.entry)
                        let detail = await media.detail(for: entry)
                        let rows = CenterDetailHistory.releases(for: item, detail: detail, in: model)
                        let current = host.inValidityWindow && scene.mode != .cached
                        #expect(rows.filter(\.latest).map(\.id) == (current ? [entry.text("version")] : []))
                        let installed = item.installation?["manifest"]?.text("version")
                        #expect(rows.filter(\.installed).map(\.id) == (installed.map { [$0] } ?? []))
                        if scene.page == .installed {
                            #expect(rows.contains { $0.installed && $0.latest == current && $0.id == entry.text("version") })
                        }
                    }
                }
                let center = WorkspaceComponents(workspace: host.workspace, review: .constant(nil),
                                                 client: client, model: model)
                    .environment(\.centerAreaClient, CenterAreaClientProvider { host.client(area: $0) })
                try await render(center, scene: scene, to: output)
                if host.artwork != nil && scene.name == "discover" {
                    #expect(host.imageRequests.isEmpty)
                }
                if feed != nil && scene.mode == .missingImages {
                    let banners = host.imageRequests.filter { $0["asset"] == .string("banner") }
                    #expect(!banners.isEmpty)
                    #expect(banners.allSatisfy { $0["component"] == .string("weather") })
                }
            }
        }
    }

    private static var scenes: [Scene] {
        var list = [
            Scene(name: "discover"),
            Scene(name: "catalog", page: .all),
            Scene(name: "weather", component: "weather"),
            Scene(name: "permissions", component: "weather", tab: .permissions),
            Scene(name: "history", component: "weather", tab: .history),
            Scene(name: "history-cached", page: .installed, component: "library", tab: .history, mode: .cached),
            Scene(name: "review", width: 480, height: 510, review: true),
            Scene(name: "update-review", component: "calendar", width: 480, height: 510, review: true),
            Scene(name: "installed", page: .installed),
            Scene(name: "manage", page: .installed, component: "library", tab: .manage),
            Scene(name: "manage-multiple", page: .installed, component: "calendar", tab: .manage),
            Scene(name: "join", page: .installed, component: "pdf", tab: .manage),
            Scene(name: "updates", page: .updates),
            Scene(name: "sources", page: .sources),
            Scene(name: "sources-en", page: .sources, language: .english, namedHost: true),
            Scene(name: "sources-cached", page: .sources, mode: .cached, namedHost: true),
            Scene(name: "narrow-installed", page: .installed, language: .english, width: 550, height: 720,
                  dark: true, type: .init(ui: 18), namedHost: true),
            Scene(name: "dark", dark: true, accent: .orange),
            Scene(name: "narrow", width: 550, height: 720, dark: true, accent: .orange),
            Scene(name: "narrow-weather", component: "weather", width: 550, height: 720),
            Scene(name: "narrow-review", width: 360, height: 350, review: true),
            Scene(name: "narrow-manage", page: .installed, component: "pdf", tab: .manage, width: 550, height: 480),
            Scene(name: "short", width: 980, height: 420),
            Scene(name: "discover-en", language: .english, accent: .purple),
            Scene(name: "weather-en", component: "weather", language: .english, dark: true, accent: .pink),
            Scene(name: "large-ui", language: .english, width: 830, height: 680, type: .init(ui: 20)),
            Scene(name: "large-content", component: "weather", type: .init(content: 28)),
            Scene(name: "large-code", page: .sources, type: .init(code: 26)),
            Scene(name: "search-pdf", page: .search("合并 PDF")),
            Scene(name: "search-finance", page: .search("账单")),
            Scene(name: "search-empty", page: .search("missing component xyz")),
            Scene(name: "missing-images", mode: .missingImages),
            Scene(name: "legacy", component: "weather", mode: .legacy),
            Scene(name: "legacy-updates", page: .updates, mode: .legacy),
            Scene(name: "failed-updates", page: .updates, mode: .updatesUnavailable),
            Scene(name: "current-updates", page: .updates, mode: .noUpdates),
            Scene(name: "cached", page: .all, mode: .cached),
            Scene(name: "unavailable", page: .all, mode: .unavailable),
            Scene(name: "empty", page: .installed, mode: .empty)
        ]
        for key in ["productivity", "knowledge", "developer", "finance"] {
            list.append(Scene(name: "category-" + key, page: .category(key)))
        }
        for width in [980, 830, 705, 704, 570, 569, 550] {
            list.append(Scene(name: "catalog-\(width)", page: .all, width: CGFloat(width), height: 720))
        }
        return list
    }

    private func render(_ content: some View, scene: Scene, to output: URL) async throws {
        let size = NSSize(width: scene.width, height: scene.height)
        let root = content.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.desktopTypography, scene.type)
            .environment(\.desktopAccent, DesktopAccent(scene.accent))
            .environment(\.colorScheme, scene.dark ? .dark : .light)
            .environment(\.locale, Locale(identifier: scene.language.rawValue))
            .font(scene.type.uiFont(.body))
            .tint(scene.accent)
        // Render the native content without ordering a window, activating the
        // app, recording the screen or changing the system appearance.
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scene.dark ? .darkAqua : .aqua)
        let view = NSHostingView(rootView: root)
        window.contentView = view
        defer { window.close() }
        for _ in 0..<4 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(90))
        }
        view.layoutSubtreeIfNeeded()
        #expect(!window.isVisible && view.bounds.size == size)
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(scene.width),
            pixelsHigh: Int(scene.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: output, options: .atomic)
    }
}
#endif
