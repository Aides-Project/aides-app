import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct CenterAppearanceTests {
    @Test func updateChoicesKeepTheirWireValuesAndOrder() {
        let item = ComponentJSON.object(["id": .string("sample"), "updatePolicy": .string("notify")])
        let center = ComponentUpdatePolicyField(item: item, location: .center) { _ in Issue.record("Unexpected write") }
        let sources = ComponentUpdatePolicyField(item: item, location: .sources) { _ in Issue.record("Unexpected write") }
        #expect(center.options.map(\.value) == ["auto", "notify", "manual"])
        #expect(sources.options.map(\.value) == ["manual", "notify", "auto"])
        #expect(center.options.map(\.title) == [L10n.text("Automatic"), L10n.text("Notify"), L10n.text("Manual")])
        #expect(sources.options.map(\.title) == Array(center.options.map(\.title).reversed()))
    }

    private func embedded<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = embedded(type, in: child) { return match }
        }
        return nil
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func sidebarRetainsQueryAndHistoryAcrossLiveThemeChanges() async throws {
        _ = NSApplication.shared
        let workspace = Workspace(preview: true)
        let client = ComponentClient(area: nil) { _ in throw URLError(.notConnectedToInternet) }
        let model = CenterModel(workspace: workspace, client: client)
        model.navigate(.installed)
        model.search("天气 Weather")
        let visit = model.navigationID
        func sidebar(_ theme: DesktopTheme, dark: Bool, size: Int) -> some View {
            CenterSidebar(width: 176, focusToken: 0, closeOverlay: {}, escape: {})
                .environment(model)
                .environment(\.desktopAccent, DesktopAccent(theme: theme))
                .environment(\.desktopTypography, DesktopTypography(ui: size))
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: 176, height: 550)
        }
        let host = NSHostingView(rootView: sidebar(.sunlitIsle, dark: false, size: 13))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 176, height: 550),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let search = try #require(embedded(NSTextField.self, in: host))
        try #require(search.accessibilityIdentifier() == "component-center-search")
        try #require(window.makeFirstResponder(search))
        let editor = try #require(search.currentEditor() as? NSTextView)
        let range = NSRange(location: 1, length: 1)
        editor.setSelectedRange(range)
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                let size = dark ? 20 : 13
                host.rootView = sidebar(theme, dark: dark, size: size)
                try await Task.sleep(for: .milliseconds(40))
                host.layoutSubtreeIfNeeded()
                #expect(search.currentEditor() === editor)
                #expect(editor.string == "天气 Weather" && editor.selectedRange() == range)
                #expect(search.font?.pointSize == DesktopTypography(ui: size).pointSize(for: .sidebar))
                #expect(search.bounds.width > 0)
                #expect(model.navigationID == visit && model.page == .search("天气 Weather"))
            }
        }
        model.back()
        #expect(model.page == .installed && model.canForward)
        model.forward()
        #expect(model.searchText == "天气 Weather")
        #expect(!window.isVisible)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func bothPolicyFieldsExposeTheCurrentChoiceWithoutWriting() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 230, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for location in [ComponentUpdatePolicyField.Location.center, .sources] {
            let item = ComponentJSON.object(["id": .string("sample"), "updatePolicy": .string("manual")])
            let root = ComponentUpdatePolicyField(item: item, location: location) { _ in Issue.record("Unexpected write") }
                .environment(\.desktopAccent, DesktopAccent(theme: .study))
                .environment(\.desktopTypography, DesktopTypography(ui: 20))
                .frame(width: 230, height: 300)
            let host = NSHostingView(rootView: root)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let trigger = try #require(embedded(DesktopPickerTrigger.self, in: host))
            #expect(trigger.accessibilityIdentifier() == "component-update-policy-sample")
            #expect(trigger.accessibilityRole() == .popUpButton)
            #expect(trigger.accessibilityValue() as? String == L10n.text("Manual"))
            #expect(trigger.bounds.width > 0 && trigger.bounds.width <= 230)
        }
        #expect(!window.isVisible)
    }
}
