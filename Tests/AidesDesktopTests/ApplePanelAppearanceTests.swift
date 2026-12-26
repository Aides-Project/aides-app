#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Only in-process hosting views and temporary preferences. No file picker,
/// location service, WeatherKit request or actual source is opened.
@MainActor
struct ApplePanelAppearanceTests {
    private func descendants<T: NSView>(_ type: T.Type, of view: NSView) -> [T] {
        var views = view.subviews.flatMap { descendants(type, of: $0) }
        if let match = view as? T { views.append(match) }
        return views
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_APPLE_SOURCE_WINDOWS"] != nil))
    func fileAccessoryFollowsBindingWithoutChangingSystemPanel() async throws {
        let domain = "test.apple-location." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        prefs.set(DesktopTheme.study.rawValue, forKey: DesktopTheme.preferenceKey)
        prefs.set(DesktopAppearance.dark.rawValue, forKey: "aides.appearance")
        let selection = AppleFileLocationSelection()
        let host = NSHostingView(rootView: AppleFileLocationAccessory(selection: selection).defaultAppStorage(prefs))
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                            styleMask: .titled, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.appearance = NSAppearance(named: .aqua)
        panel.contentView = host
        for synced in [false, true, false] {
            selection.syncFolder = synced
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let picker = try #require(descendants(DesktopPickerTrigger.self, of: host).first)
            #expect(picker.accessibilityLabel() == L10n.lookup("File location on this Mac"))
            let label = synced ? "OneDrive, Google Drive or another synced folder on this Mac" :
                                 "This Mac, mounted volume or iCloud Drive"
            #expect(picker.accessibilityValue() as? String == L10n.lookup(label))
            #expect(panel.appearance?.name == .aqua)
            #expect(!panel.isVisible)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_APPLE_SOURCE_WINDOWS"] != nil))
    func weatherStartsLockedWithNoChosenTimeZone() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_APPLE_SOURCE_WINDOWS"])
        let root = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let domain = "test.weather-form." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        let strings = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(strings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                strings.language = language
                let compact = language == .simplifiedChinese
                let size = CGSize(width: compact ? 320 : 480, height: 440)
                prefs.set((compact ? DesktopAppearance.dark : .light).rawValue, forKey: "aides.appearance")
                prefs.set((compact ? DesktopTheme.blueprint : .study).rawValue, forKey: DesktopTheme.preferenceKey)
                prefs.set(compact ? 20 : 13, forKey: DesktopTypography.uiKey)
                let content = WeatherLocationForm { _ in Issue.record("Unexpected location confirmation") }
                    .defaultAppStorage(prefs)
                    .frame(width: size.width, height: size.height)
                let host = NSHostingView(rootView: content)
                let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                                    styleMask: .titled, backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                defer { panel.close() }
                panel.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(180))
                host.layoutSubtreeIfNeeded()
                #expect(!panel.isVisible && host.bounds.size == size)
                #expect(!descendants(NSTextField.self, of: host).contains { $0.isEditable })
                let picker = try #require(descendants(DesktopPickerTrigger.self, of: host).first)
                #expect(picker.accessibilityLabel() == L10n.text("Forecast time zone"))
                #expect(picker.accessibilityValue() as? String == L10n.text("Choose a time zone"))
                #expect(picker.intrinsicContentSize.height >= (compact ? 40 : 30))
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: root.appending(path: "weather-" + language.rawValue + ".png"))
            }
        }
    }
}
#endif
