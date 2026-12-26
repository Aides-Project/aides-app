import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentPickerLocaleTests {
    private func page(_ version: Int, preferences: [String]? = nil) throws -> ComponentPage {
        let title = version < 3 ? "Filter" : "@l10n:filter"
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
    @Test func switchingAppAndComponentPreferencesIndependently() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults)
        try DesktopLocalization.$shared.withValue(settings) {
            let pages = try (2...4).map { try page($0) }
            settings.language = .simplifiedChinese
            #expect(pages.allSatisfy { $0.copy.emptySelectionLabel == "None" && $0.title == "Filter" })
            settings.componentLanguage = "follow"
            #expect(pages.allSatisfy { $0.copy.emptySelectionLabel == "无" && $0.title == "筛选" })
            settings.language = .english
            #expect(pages.allSatisfy { $0.copy.emptySelectionLabel == "None" && $0.title == "Filter" })
            settings.componentLanguage = "zh-Hans"
            #expect(pages.allSatisfy { $0.copy.emptySelectionLabel == "无" && $0.title == "筛选" })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_LOCALE"] == "1"))
    func nativeMenusRefreshWithoutEditingDrafts() async throws {
        func popup(in view: NSView) -> NSPopUpButton? {
            if let menu = view as? NSPopUpButton { return menu }
            return view.subviews.lazy.compactMap { popup(in: $0) }.first
        }

        for version in 1...4 {
            let draft = ComponentJSON.object(["filter": .string(""), "draft": .string("None")])
            func renderer(_ tag: String) throws -> ComponentRenderer {
                ComponentRenderer(page: try page(version, preferences: [tag]), data: [:],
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
            for (tag, expected) in [("en", "None"), ("zh-Hans", "无"), ("en", "None")] {
                host.rootView = try renderer(tag)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                let menu = try #require(popup(in: host))
                #expect(menu.titleOfSelectedItem == expected)
                #expect(menu.itemTitles == [expected, "Original"])
                print("Picker v\(version) \(tag)", menu.itemTitles)
            }
        }
    }
    #endif
}
