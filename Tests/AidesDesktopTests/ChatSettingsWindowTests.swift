#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatSettingsWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CHAT_SETTINGS_EVIDENCE"] != nil))
    func isolatedChatSettingsWindows() async throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_SETTINGS_EVIDENCE"])
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "chat-settings." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: preferences)
        let workspace = Workspace(preview: true)
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        var chat = Chat(title: "Planning · 计划", role: .task)
        chat.modelID = local.id
        chat.messages = [Message("Tuesday meeting · 周二会议", role: .user)]
        workspace.state.chats = [chat]
        workspace.state.tasks = []
        workspace.state.settings.preference = "Use local time · 使用本地时间"
        let edit = ChatSettingEdit.archive(chat: chat.id, area: nil, project: nil)
        let archive = try #require(ChatSettingRequest(edit, in: workspace))
        let preference = try #require(ChatSettingRequest(.preference, in: workspace))
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        try await DesktopLocalization.$shared.withValue(language) {
            for (width, height, font, dark) in [(520, 374, 13, false), (550, 410, 20, true), (320, 300, 20, true)] {
                for locale in [AppLanguage.english, .simplifiedChinese] {
                    language.language = locale
                    let size = NSSize(width: width, height: height)
                    let type = DesktopTypography(ui: font)
                    @MainActor func capture(_ name: String, _ content: some View) async throws {
                        let view = NSHostingView(rootView: content
                            .frame(width: size.width, height: size.height)
                            .background(DesktopSurface.content(in: dark ? .dark : .light))
                            .defaultAppStorage(preferences)
                            .environment(\.desktopTypography, type)
                            .environment(\.colorScheme, dark ? .dark : .light)
                            .environment(\.desktopAccent, DesktopAccent(dark ? .orange : .blue))
                            .font(type.uiFont(.body)))
                        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                        window.isReleasedWhenClosed = false
                        defer { window.close() }
                        window.contentView = view
                        view.layoutSubtreeIfNeeded()
                        try await Task.sleep(for: .milliseconds(120))
                        view.layoutSubtreeIfNeeded()
                        #expect(!window.isVisible && view.bounds.size == size)
                        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                        view.cacheDisplay(in: view.bounds, to: image)
                        let data = try #require(image.representation(using: .png, properties: [:]))
                        let filename = "\(name)-\(width)x\(height)-\(font)-\(locale.rawValue)" + (dark ? "-dark" : "-light")
                        try data.write(to: folder.appending(path: filename + ".png"))
                    }
                    try await capture("archive", ChatSettingsSheet(workspace: workspace, request: archive))
                    try await capture("preference", ChatSettingsSheet(workspace: workspace, request: preference))
                    try await capture("context", ChatContextPicker(workspace: workspace, chat: chat, model: local,
                        target: target, reference: chat.messages.first, consume: { _ in Issue.record("Unexpected edit") }))
                }
            }
        }
        #expect(workspace.turnSelections.isEmpty)
        #expect(workspace.state.chats.first?.archivedAt == nil)
        #expect(workspace.state.settings.preference == "Use local time · 使用本地时间")
    }
}
#endif
