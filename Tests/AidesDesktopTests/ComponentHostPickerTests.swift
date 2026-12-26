#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentHostPickerTests {
    // The host uses two paths for an interactive v4 field and a v3 picker.
    // Inspect the real control while the draft and its stable ID stay fixed.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_LOCALE"] == "1"))
    func selectedLabelTracksLanguageAndThemeWithoutEditingForm() async throws {
        for version in [3, 4] {
            let picker = ComponentJSON.object([
                "type": .string("picker"), "id": .string("status"), "title": .string("@l10n:status"),
                "options": .array([.string("open")]), "optionLabels": .array([.string("@l10n:open")])
            ])
            let layout = ComponentJSON.object(["title": .string("@l10n:status"),
                "presentationVersion": .number(Double(version)), "layout": .array([picker])])
            let tables: [String: ComponentJSON] = [
                "en": .object(["status": .string("Status"), "open": .string("Open")]),
                "zh-Hans": .object(["status": .string("状态"), "open": .string("进行中")])
            ]
            let draft = ComponentJSON.object(["status": .string("open"), "notes": .string("草稿")])
            func content(_ tag: String, _ theme: DesktopTheme, dark: Bool, size: Int) throws -> some View {
                let page = try ComponentPage(layout, tables: tables, preferences: [tag])
                return ComponentRenderer(page: page, data: [:],
                    state: Binding(get: { draft }, set: { _ in Issue.record("Unexpected edit") }),
                    perform: { _, _ in Issue.record("Unexpected action") },
                    navigate: { _ in Issue.record("Unexpected navigation") })
                    .fontWeight(.bold)
                    .environment(\.desktopTypography, DesktopTypography(ui: size))
                    .environment(\.desktopAccent, DesktopAccent(theme: theme))
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .frame(width: 232, height: 140)
            }
            let host = try NSHostingView(rootView: content("en", .sunlitIsle, dark: false, size: 13))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host

            func visibleTrigger(_ view: NSView) -> DesktopPickerTrigger? {
                guard !view.isHiddenOrHasHiddenAncestor else { return nil }
                if let trigger = view as? DesktopPickerTrigger, !trigger.bounds.isEmpty { return trigger }
                for child in view.subviews {
                    if let trigger = visibleTrigger(child) { return trigger }
                }
                return nil
            }
            for theme in DesktopTheme.allCases {
                for chinese in [false, true] {
                    let size = chinese ? 20 : 13
                    host.rootView = try content(chinese ? "zh-Hans" : "en", theme, dark: chinese, size: size)
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(40))
                    host.layoutSubtreeIfNeeded()
                    let control = try #require(visibleTrigger(host))
                    #expect(control.accessibilityRole() == .popUpButton)
                    #expect(control.accessibilityLabel() == (chinese ? "状态" : "Status"))
                    #expect(control.accessibilityValue() as? String == (chinese ? "进行中" : "Open"))
                    #expect(control.bounds.height >= CGFloat(size + 16))
                    let bounds = control.convert(control.bounds, to: host)
                    #expect(host.bounds.insetBy(dx: -1, dy: -1).contains(bounds))
                }
            }
            #expect(!window.isVisible)
        }
    }
}
#endif
