#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ShortcutPickerTests {
    /// A synthetic panel only. Never enumerates actual shortcuts or activates an application.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SHORTCUT_WINDOWS"] != nil))
    func isolatedPickerAtLargeInterfaceSize() async throws {
        let destination = try #require(ProcessInfo.processInfo.environment["AIDES_SHORTCUT_WINDOWS"])
        let directory = URL(fileURLWithPath: destination)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(20, forKey: DesktopTypography.uiKey)
        let strings = DesktopLocalization(preferences: preferences)
        let item = ShortcutIdentity(id: UUID(), name: "Synthetic note")
        let catalog = ShortcutCatalog(items: [item], version: "10.0")
        try await DesktopLocalization.$shared.withValue(strings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                strings.language = language
                let isDark = language == .simplifiedChinese
                preferences.set((isDark ? DesktopAppearance.dark : .light).rawValue, forKey: "aides.appearance")
                let content = ShortcutSelection(catalog: catalog, actions: ShortcutScope.allowed,
                                                inspect: { _ in Issue.record("Unexpected inspection") },
                                                finish: { _ in Issue.record("Unexpected choice") })
                    .defaultAppStorage(preferences)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.locale, Locale(identifier: language.rawValue))
                    .environment(\.colorScheme, isDark ? .dark : .light)
                let view = NSHostingView(rootView: content)
                let size = view.fittingSize
                #expect(size.width == 480 && size.height > 300 && size.height < 740)
                let window = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                                     styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.ignoresMouseEvents = true
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                window.contentView = view
                defer { window.close() }
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                view.layoutSubtreeIfNeeded()
                #expect(!window.isVisible)
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("shortcut-" + language.rawValue + ".png"))
            }
        }
    }
}
#endif
