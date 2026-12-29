#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

/// The only accessible UI and the only peer are in this test process.
@MainActor @Suite(.serialized)
struct MessageLocationWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LOCATION_RENDER"] != nil))
    func explicitChoice() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_LOCATION_RENDER"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let original = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(original, forName: key) }
        for language in [AppLanguage.simplifiedChinese, .english] {
            var domain = original
            domain["aides.language"] = language.rawValue
            defaults.setVolatileDomain(domain, forName: key)
            let name = "synthetic.draft.host." + UUID().uuidString
            let settings = try #require(UserDefaults(suiteName: name))
            defer { settings.removePersistentDomain(forName: name) }
            let localization = DesktopLocalization(preferences: settings)
            localization.language = language
            try await DesktopLocalization.$shared.withValue(localization) {
                for (here, cloud) in [(false, true), (false, false), (true, false)] {
                    let zh = language == .simplifiedChinese
                    let route = cloud ? "cloud" : here ? "device" : "paired"
                    let prefix = folder.appendingPathComponent((zh ? "zh-" : "en-") + route)
                    try await exercise(here, cloud: cloud, zh: zh, prefix: prefix)
                }
            }
        }
    }

    private func exercise(_ here: Bool, cloud: Bool, zh: Bool, prefix: URL) async throws {
        let peer = try FollowWindowPeer(cloud: cloud)
        defer { peer.close() }
        if !cloud {
            peer.model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
            peer.state.models = [peer.model]
            peer.state.supportsLocalSolo = true
        }
        peer.state.chats[0].modelID = peer.model.id
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device, local: here)
            workspace.files.stop()
            let view = ChatTimelineFixture(workspace: workspace, chat: peer.chat, width: cloud ? 430 : 820,
                                           height: 720, dark: cloud, type: .init(ui: cloud ? 17 : 14))
            defer { view.window.close() }
            try await view.settle { view.find(ComposerTextView.self).count == 1 }
            let editor = try #require(view.find(ComposerTextView.self).first)
            let message = zh ? "请对照两份报价。" : "Compare the two estimates."
            editor.insertText(message, replacementRange: NSRange(location: 0, length: 0))
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-model-destination" }
            try await view.press("chat-model-this-mac-only")
            if !here {
                try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-model-location-conflict" }
                try FollowUpInteractionTests().pressReturn(editor)
                try FollowUpInteractionTests().pressReturn(editor, flags: .command)
            }
            try await view.settle()
            try await Task.sleep(for: .milliseconds(150))
            #expect(peer.initialBodies.isEmpty && editor.string == message)
            try view.capture(to: prefix.appendingPathExtension("png"))
            if !here {
                try await view.press("chat-model-this-mac-only")
                try await view.settle()
                #expect(peer.initialBodies.isEmpty && editor.string == message)
            }
        }
    }
}
#endif
