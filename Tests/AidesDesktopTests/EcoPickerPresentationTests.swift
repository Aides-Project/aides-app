#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct EcoPickerPresentationTests {
    // A Jira choice is a business input. Its empty value must stay empty
    // while the host changes appearance, even if the service requires it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_LOCALE"] == "1"))
    func requiredChoiceStaysUnsetInJiraScreen() async throws {
        _ = NSApplication.shared
        let fixture = GroupJiraFieldsTests()
        let request = try #require(JiraFields.Read.types(fixture.resource).choices(fixture.output([fixture.type])).first)
        let priority = fixture.field("priority", "option", "1 · Urgent\n2 · Routine")
        let screen = try #require(JiraFields(fixture.screen([priority]), for: request))

        func content(_ chinese: Bool, _ theme: DesktopTheme, dark: Bool) -> some View {
            let typography = DesktopTypography(ui: dark ? 20 : 13)
            return JiraScreenEditor(screen: screen, language: chinese ? .simplifiedChinese : .english, account: "Example",
                                    submit: { _ in Issue.record("Unexpected submission") },
                                    cancel: { Issue.record("Unexpected cancellation") })
                .font(typography.uiFont(.body))
                .environment(\.desktopTypography, typography)
                .environment(\.desktopAccent, DesktopAccent(theme: theme))
                .environment(\.colorScheme, dark ? .dark : .light)
                .padding(12).frame(width: 320, alignment: .leading)
        }

        let host = NSHostingView(rootView: content(false, .sunlitIsle, dark: false))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host

        func controls(_ view: NSView) -> [DesktopPickerTrigger] {
            guard !view.isHiddenOrHasHiddenAncestor else { return [] }
            if let picker = view as? DesktopPickerTrigger, !picker.bounds.isEmpty { return [picker] }
            return view.subviews.flatMap { controls($0) }
        }

        for theme in DesktopTheme.allCases {
            for chinese in [false, true] {
                for dark in [false, true] {
                    host.rootView = content(chinese, theme, dark: dark)
                    window.setContentSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(40))
                    host.layoutSubtreeIfNeeded()
                    let pickers = controls(host)
                    try #require(pickers.count == 1)
                    let picker = pickers[0]
                    #expect(picker.accessibilityLabel() == (chinese ? "priority（必填）" : "priority (required)"))
                    #expect(picker.accessibilityValue() as? String == (chinese ? "请选择…" : "Choose…"))
                    #expect(picker.isAccessibilityEnabled())
                    let bounds = picker.convert(picker.bounds, to: host)
                    #expect(host.bounds.insetBy(dx: -1, dy: -1).contains(bounds))
                }
            }
        }
    }
}
#endif
