import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentPickerLocaleTests {
    private func page(_ version: Int, preferences: [String]? = nil, fixedTitle: Bool = false) throws -> ComponentPage {
        let title = fixedTitle ? "Test" : (version < 3 ? "Filter" : "@l10n:filter")
        let picker = ComponentJSON.object([
            "type": .string("picker"), "id": .string("filter"), "title": .string(title),
            "options": .array([.string("Original")])
        ])
        let content = ComponentJSON.object(["title": .string(title), "layout": .array([picker])])
            .updating("presentationVersion", version == 1 ? nil : .number(Double(version)))
            .updating("translations", version == 2 ? .object(["Filter": .string("筛选"), "None": .string("Override")]) : nil)
        return try ComponentPage(content, tables: [
            "en": .object(["filter": .string("Filter")]),
            "zh-Hans": .object(["filter": .string("筛选")])
        ], preferences: preferences)
    }

    @Test func fallbackUsesFirstSupportedComponentLanguage() throws {
        for version in 1...4 {
            for (tags, expected) in [(["zh-CN"], "无"), (["en", "zh-Hans"], "None"),
                                     (["fr", "zh-SG"], "无"), (["zh-Hant"], "None")] {
                let copy = try page(version, preferences: tags).copy
                #expect(copy.emptySelectionLabel == expected)
            }
        }
        let english = ComponentCopy(tables: ["en": .object([:])], preferences: ["zh-Hans"])
        #expect(english.emptySelectionLabel == "None")
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_LOCALE"] == "1"))
    func openLanguagePickersTrackTheSameInterfacePreference() async throws {
        _ = NSApplication.shared
        let suite = "aides-language-picker-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults)
        settings.language = .english
        func picker(in root: NSView) -> DesktopPickerTrigger? {
            if let picker = root as? DesktopPickerTrigger, picker.accessibilityIdentifier() == "settings-language" {
                return picker
            }
            for child in root.subviews {
                if let picker = picker(in: child) { return picker }
            }
            return nil
        }
        let windows = [240, 440].map { width in
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 100),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let root = DesktopLocalization.$shared.withValue(settings) {
                LanguagePicker().frame(width: CGFloat(width), height: 100)
            }
            window.contentView = NSHostingView(rootView: root)
            return window
        }
        defer { for window in windows { window.close() } }
        for language in [AppLanguage.english, .simplifiedChinese, .system, .english] {
            settings.language = language
            for _ in 0..<4 {
                for window in windows { window.contentView?.layoutSubtreeIfNeeded() }
                try await Task.sleep(for: .milliseconds(30))
            }
            for window in windows {
                let content = try #require(window.contentView)
                let trigger = try #require(picker(in: content))
                #expect(trigger.accessibilityLabel() == L10n.lookup("Language", language: language))
                #expect(trigger.accessibilityValue() as? String == language.label(in: language))
                #expect(!window.isVisible)
            }
        }
    }

    @Test func switchingLanguageRefreshesExistingPagesAndEmptyOptions() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults)
        try DesktopLocalization.$shared.withValue(settings) {
            let pages = try (2...4).map { try page($0) }
            settings.language = .simplifiedChinese
            defaults.set("en", forKey: "aides.componentLanguage")
            #expect(pages.allSatisfy { $0.copy.emptySelectionLabel == "无" && $0.title == "筛选" })
            settings.language = .english
            #expect(pages.allSatisfy { $0.copy.emptySelectionLabel == "None" && $0.title == "Filter" })
            settings.language = .simplifiedChinese
            #expect(pages.allSatisfy { $0.copy.emptySelectionLabel == "无" && $0.title == "筛选" })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_LOCALE"] == "1"))
    func nativeMenusRefreshWithoutEditingDrafts() async throws {
        // Keep title, source options, selection, direction and host locale fixed.
        // Only the label of the empty option can change these offscreen frames.
        for version in 1...4 {
            let draft = ComponentJSON.object(["filter": .string(""), "draft": .string("None")])
            func renderer(_ tag: String) throws -> ComponentRenderer {
                ComponentRenderer(page: try page(version, preferences: [tag], fixedTitle: true), data: [:],
                    state: Binding(get: { draft }, set: { _ in Issue.record("Unexpected draft change") }),
                    perform: { _, _ in Issue.record("Unexpected action") },
                    navigate: { _ in Issue.record("Unexpected navigation") }, preview: true)
            }
            let host = try NSHostingView(rootView: renderer("en"))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 100),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            func frame(_ tag: String) async throws -> Data {
                host.rootView = try renderer(tag)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let pixels = try #require(bitmap.bitmapData)
                return Data(bytes: pixels, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
            }
            let english = try await frame("en")
            let chinese = try await frame("zh-Hans")
            let restored = try await frame("en")
            #expect(english != chinese, "v\(version) did not refresh the empty label")
            #expect(english == restored, "v\(version) did not restore the English label")
        }
    }
    #endif
}
