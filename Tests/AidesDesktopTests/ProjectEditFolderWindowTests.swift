#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectEditFolderWindowTests {
    @Test func fileAccessIsDiscoverableAlongsideChecks() {
        #expect(ContextPage.checks.title == ccText("Files & checks", "文件与检查"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_EDIT_FOLDER_EVIDENCE"] != nil))
    func nativePermissionControls() async throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_EDIT_FOLDER_EVIDENCE"])
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "test.aides.edit.folder." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: defaults)
        let key = UserDefaults.argumentDomain
        let original = UserDefaults.standard.volatileDomain(forName: key)
        try await DesktopLocalization.$shared.withValue(local) {
            for (narrow, language) in [(false, AppLanguage.english), (true, .simplifiedChinese), (true, .english)] {
                UserDefaults.standard.setVolatileDomain(original.merging(["aides.language": language.rawValue]) { _, new in new },
                                                          forName: key)
                defer { UserDefaults.standard.setVolatileDomain(original, forName: key) }
                local.language = language
                let width: CGFloat = narrow ? 330 : 520
                let typography = DesktopTypography(ui: narrow ? 18 : 14)
                var draft = ProjectEditFolderDraft()
                draft.mode = .direct
                draft.recursive = true
                draft.exclusions = narrow ? "阅读/草稿" : "reading/drafts"
                let fields = ProjectEditFolderFields(draft: Binding(get: { draft }, set: { draft = $0 }))
                    .desktopUIFont(.body).padding(16).frame(width: width)
                    .background(Color(nsColor: .windowBackgroundColor)).desktopColors()
                    .environment(\.desktopTypography, typography)
                    .environment(\.colorScheme, narrow ? .dark : .light)
                let host = NSHostingView(rootView: fields)
                let window = NSPanel(contentRect: .init(origin: .zero, size: host.fittingSize),
                                     styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.ignoresMouseEvents = true
                window.alphaValue = 0
                window.contentView = host
                defer { window.close() }
                try await Task.sleep(for: .milliseconds(250))
                window.setContentSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                #expect(host.bounds.width <= width + 1)
                let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let data = try #require(image.representation(using: .png, properties: [:]))
                let file = language == .english ? "fields-330-en-dark.png" : "fields-330-zh-dark.png"
                try data.write(to: folder.appending(path: narrow ? file : "fields-520-en-light.png"))
                @MainActor func toggle(in view: NSView) -> NSSwitch? {
                    if let item = view as? NSSwitch { return item }
                    for child in view.subviews {
                        if let item = toggle(in: child) { return item }
                    }
                    return nil
                }
                let control = try #require(toggle(in: host))
                #expect(control.state == .on)
                _ = control.accessibilityPerformPress()
                try await Task.sleep(for: .milliseconds(120))
                #expect(!draft.recursive && !draft.access.includes("reading/weekly.py"))
            }
        }
    }
}
#endif
