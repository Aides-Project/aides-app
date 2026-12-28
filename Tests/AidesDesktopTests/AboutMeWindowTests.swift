#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

private final class AboutMeTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            guard let url = request.url, url.host == "127.0.0.1", url.port == 53843 else { throw ServerError.invalidResponse }
            let token = request.value(forHTTPHeaderField: "Authorization")
            let response = try #require(HTTPURLResponse(url: url, statusCode: token == "Bearer legacy" ? 404 : 200,
                                                        httpVersion: nil, headerFields: nil))
            let data: Data
            if url.path.hasSuffix("/context/options") {
                var options = ContextOptions(revision: 0, items: [], supportsMessageOnly: true)
                options.supportsPreferredName = true
                data = try AppJSON.encoder().encode(options)
            } else {
                let id = try #require(UUID(uuidString: url.lastPathComponent))
                var value = AboutMe(workspace: id)
                if token == "Bearer populated" {
                    value.preferredName = .init("Orchid-兰", revision: 1)
                    value.scheduleTimeZone = .init("Asia/Tokyo", revision: 1)
                }
                data = try AppJSON.encoder().encode(value)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}

@MainActor struct AboutMeWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ABOUT_SCREENSHOTS"] != nil))
    func syntheticWindows() async throws {
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_ABOUT_SCREENSHOTS"]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "about-me-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let locale = DesktopLocalization(preferences: prefs)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AboutMeTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        _ = NSApplication.shared
        try await DesktopLocalization.$shared.withValue(locale) {
            for mode in ["blank","populated","legacy","offline","sources","cloud","clock"] {
                let zh = ["populated","offline","sources"].contains(mode)
                let narrow = mode == "populated"
                locale.language = zh ? .simplifiedChinese : .english
                let prefsDomain = UserDefaults.argumentDomain
                let defaults = UserDefaults.standard
                let saved = defaults.volatileDomain(forName: prefsDomain)
                var arguments = saved
                arguments["aides.language"] = locale.language.rawValue
                defaults.setVolatileDomain(arguments, forName: prefsDomain)
                defer { defaults.setVolatileDomain(saved, forName: prefsDomain) }
                let workspace = Workspace(preview: true)
                try #require(workspace.isPreview)
                if mode != "offline" {
                    let peer = try ServerClient.$testSession.withValue(session) {
                        ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53843"),
                                     credential: .init(token: mode, deviceID: UUID()), requests: ConnectionRequests(revoked: {}))
                    }
                    workspace.previewPeer(peer, cursor: .init(workspaceID: UUID(), generation: UUID(), position: 0))
                } else { workspace.connectionError = "Offline" }
                let root: AnyView
                if ["sources","cloud"].contains(mode) {
                    let model = try #require(workspace.state.chatModels.first { $0.kind.isLocal == (mode == "sources") })
                    var chat = Chat(title: "Workshop", role: .task)
                    chat.modelID = model.id
                    workspace.state.chats = [chat]
                    let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
                    root = AnyView(ChatContextPicker(workspace: workspace, chat: chat, model: model, target: target, consume: { _ in }))
                } else if mode == "clock" {
                    root = AnyView(ClockFixture(workspace: workspace))
                } else {
                    root = AnyView(VStack(alignment: .leading) {
                        DesktopSectionHeader(SettingsPane.aboutMe.title).padding(16)
                        Divider()
                        AboutMeSettings(workspace: workspace) { _ in }
                    })
                }
                let type = DesktopTypography(ui: narrow ? 20 : 15)
                let size = CGSize(width: narrow ? 390 : 740, height: narrow ? 860 : 710)
                let view = NSHostingView(rootView: root.frame(width: size.width, height: size.height)
                    .background(DesktopTheme.sunlitIsle.palette(dark: narrow).surface.color)
                    .desktopColors().defaultAppStorage(prefs).environment(\.desktopTypography, type)
                    .environment(\.colorScheme, narrow ? .dark : .light).environment(\.locale, L10n.locale)
                    .font(type.uiFont(.body)))
                let window = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled,.nonactivatingPanel],
                                     backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
                window.contentView = view
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.orderBack(nil)
                try await Task.sleep(for: .milliseconds(450))
                view.layoutSubtreeIfNeeded()
                #expect(view.bounds.size == size)
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                try #require(image.representation(using: .png, properties: [:])).write(to: output.appending(path: mode + ".png"))
            }
        }
    }
    private struct ClockFixture: View {
        let workspace: Workspace
        @ViewState var draft: ScheduleDraft = {
            var value = ScheduleDraft()
            value.initialize(.init("Asia/Tokyo", revision: 1), device: .gmt)
            value.setTime("09:00")
            return value
        }()
        var body: some View {
            Form {
                Section {
                    ScheduleEditorClock(workspace: workspace, device: .gmt, draft: $draft)
                    if let next = draft.preview(weekday: 4), let zone = draft.zoneID {
                        SettingsDetail("First run if enabled now", value: AutomationPresentation.timestamp(
                            Int(next.timeIntervalSince1970), zone: zone, local: TimeZone(identifier: "America/Los_Angeles")!))
                    }
                } header: { DesktopSectionHeader("Schedule") }
            }.formStyle(.desktopSettings)
        }
    }
}
#endif
