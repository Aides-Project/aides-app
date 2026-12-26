#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension GroupH04uiTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_BOT_UI_EVIDENCE"] != nil))
    func nativeChannelReviewLayouts() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_BOT_UI_EVIDENCE"])
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let workspace = Workspace()
        let suite = "aides.bot.render." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(local) {
            for chinese in [false,true] {
                for dark in [false,true] {
                    let f = Fixture(chinese ? "telegram" : "discord")
                    f.template = chinese ? "status.zh" : "status.en"
                    let locale = chinese ? "zh-Hans" : "en"
                    local.language = chinese ? .simplifiedChinese : .english
                    f.client.componentPreferences = [locale]
                    let session = try await f.open()
                    try await f.read(session)
                    let count = f.log.count
                    let form = BotChannelForm(workspace: workspace, session: session, show: { _ in Issue.record("Unexpected navigation") })
                    let type = DesktopTypography(ui: dark ? 18 : 14)
                    let width: CGFloat = dark ? 358 : 560
                    let body = VStack(alignment: .leading, spacing: 12) {
                        if dark { form.notifications } else { form.bindings }
                    }.buttonStyle(.desktopFlat)
                        .padding(16)
                        .frame(width: width, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.desktopTypography, type)
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .font(type.uiFont(.body))
                    let view = NSHostingView(rootView: body)
                    let size = view.fittingSize
                    #expect(size.width == width && size.height > 250)
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(200))
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let png = try #require(image.representation(using: .png, properties: [:]))
                    try png.write(to: directory.appending(path: locale + (dark ? "-dark.png" : "-light.png")))
                    #expect(f.log.count == count)
                    session.close()
                }
            }
        }
    }
}
#endif
