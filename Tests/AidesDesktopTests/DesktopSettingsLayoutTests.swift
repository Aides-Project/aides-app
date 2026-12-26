import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopSettingsLayoutTests {
    @Test func formSeparatorsFollowVisibleSectionsAndRows() throws {
        for showExtra in [false, true] {
            let form = Form {
                Section {
                    VStack(alignment: .leading) { Text("Title"); Text("Explanation") }
                    if showExtra { Text("Extra") }
                    Text("Value")
                } header: {
                    DesktopSectionHeader("First")
                } footer: {
                    Text("Note")
                }
                Section("Conditional") {
                    if showExtra { Text("Visible") }
                }
                LastSection().disabled(true)
            }
            .formStyle(.desktopSettings)

            let rules = try separators(in: form)
            // Two groups with two settings each. The conditional content
            // adds one item and one complete group, never a header rule.
            try #require(rules.count == (showExtra ? 5 : 3))
            #expect(abs(rules[0] - rules[rules.count - 1]) < 0.02)
            #expect(rules[rules.count / 2] > rules[0])
        }
    }

    private struct LastSection: View {
        var body: some View {
            Section("Last") {
                ForEach(["One", "Two"], id: \.self) { Text(verbatim: $0) }
            }
        }
    }

    @Test func standaloneGroupsOmitEmptyGroupsAndDoNotBoxSingleSettings() throws {
        let single = DesktopSettingsGroup {
            VStack(alignment: .leading) { Text("Value"); Text("Hint") }
        }
        #expect(try separators(in: single).isEmpty)
        let grouped = DesktopSettingsGroups {
            single
            DesktopSettingsGroup("Empty") { EmptyView() }
            DesktopSettingsGroup("Last") { Text("One"); Text("Two") }
        }
        let rules = try separators(in: grouped)
        try #require(rules.count == 2)
        #expect(rules[0] > rules[1])
    }

    @Test func labelsReflowAtLargeInterfaceSizesWithoutSplittingTheControl() {
        func height(of content: some View, width: CGFloat, size: Int) -> CGFloat {
            let root = content.environment(\.desktopTypography, DesktopTypography(ui: size)).frame(width: width)
            return NSHostingView(rootView: root).fittingSize.height
        }
        let field = SettingsField("选择模型") { Color.clear.frame(width: 120, height: 32) }
        #expect(height(of: field, width: 320, size: 20) == 32)
        #expect(height(of: field, width: 200, size: 13) == 32)
        #expect(height(of: field, width: 200, size: 20) > 32)

        let long = SettingsDetail("ID", value: String(repeating: "a1", count: 32))
        #expect(height(of: long, width: 200, size: 20) > height(of: long, width: 680, size: 20))

        let pair = SettingsPairLayout(labelWidthLimit: 150) {
            Text("Use this Mac’s appearance or choose light or dark.")
            Color.clear.frame(width: 264, height: 60)
        }
        #expect(height(of: pair, width: 460, size: 13) == 60)
        #expect(height(of: pair, width: 380, size: 13) > 60)
    }

    @Test func changingVisibilityAndWidthPreservesTheLiveControl() async throws {
        let probe = ControlProbe()
        func form(extra: Bool, width: CGFloat, theme: DesktopTheme = .sunlitIsle) -> some View {
            Form {
                if extra { Section("Earlier") { Text("Temporary") } }
                Section("Stable") {
                    if extra { Text("Temporary") }
                    SettingsField("Target of an existing connection") {
                        probe.frame(width: 148, height: 32)
                    }
                    ForEach(0..<16, id: \.self) { Text(verbatim: String($0)) }
                }
            }
            .formStyle(.desktopSettings)
            .frame(width: width, height: 200)
            .environment(\.desktopAccent, DesktopAccent(theme: theme))
        }
        let host = NSHostingView(rootView: form(extra: false, width: 520))
        host.frame = CGRect(x: 0, y: 0, width: 520, height: 200)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let original = try #require(probe.reference.control)
        #expect(probe.reference.creations == 1)
        host.rootView = form(extra: true, width: 280)
        host.setFrameSize(CGSize(width: 280, height: 200))
        host.layoutSubtreeIfNeeded()
        #expect(probe.reference.control === original)
        #expect(probe.reference.creations == 1)
        #expect(original.isDescendant(of: host))
        #expect(original.frame.width == 148)
        let scroll = try #require(original.enclosingScrollView)
        let document = try #require(scroll.documentView)
        for _ in 0..<30 where document.bounds.height == 0 {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        #expect(document.bounds.height > scroll.contentSize.height)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 60))
        scroll.reflectScrolledClipView(scroll.contentView)
        let offset = scroll.documentVisibleRect.minY
        try #require(offset > 0)
        host.rootView = form(extra: true, width: 280, theme: .study)
        host.layoutSubtreeIfNeeded()
        #expect(scroll.documentVisibleRect.minY == offset)
        #expect(probe.reference.control === original)
    }

    @Test func aLongerSelectionKeepsTheSameFocusedPickerWhenActionsWrap() throws {
        func actions(_ selected: Int) -> some View {
            SettingsActions {
                DesktopPicker("Size", selection: .constant(selected), options: [
                    DesktopOption(1, "S"), DesktopOption(2, "A longer localized size description")
                ])
                Button("Change data source") {}
            }
            .frame(width: 300)
        }
        func picker(in view: NSView) -> DesktopPickerTrigger? {
            if let trigger = view as? DesktopPickerTrigger, !trigger.isHiddenOrHasHiddenAncestor { return trigger }
            for child in view.subviews {
                if let found = picker(in: child) { return found }
            }
            return nil
        }
        let host = NSHostingView(rootView: actions(1))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let original = try #require(picker(in: host))
        try #require(window.makeFirstResponder(original))
        let height = host.fittingSize.height
        host.rootView = actions(2)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > height)
        #expect(picker(in: host) === original)
        #expect(window.firstResponder === original)
    }

    @Test func trailingActionsKeepTheirAlignmentAndSpacingWhenStacked() throws {
        for width: CGFloat in [320, 140] {
            let first = ControlProbe(), second = ControlProbe()
            let row = SettingsActions(alignment: .trailing) {
                first.frame(width: 70, height: 32)
                second.frame(width: 90, height: 32)
            }.frame(width: width)
            let host = NSHostingView(rootView: row)
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let left = try #require(first.reference.control)
            let right = try #require(second.reference.control)
            let a = left.convert(left.bounds, to: host)
            let b = right.convert(right.bounds, to: host)
            #expect(b.maxX == width)
            if width == 320 {
                #expect(b.minX - a.maxX == 8)
                #expect(a.midY == b.midY)
            } else {
                #expect(a.maxX == width)
                #expect(abs(a.midY - b.midY) == 40)
            }
        }
    }

    private struct ControlProbe: NSViewRepresentable {
        final class Reference {
            weak var control: NSView?
            var creations = 0
        }

        let reference = Reference()

        func makeNSView(context: Context) -> NSView {
            let control = NSView()
            reference.control = control
            reference.creations += 1
            return control
        }

        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    /// Render the actual Form, including its ScrollView, offscreen. The right
    /// quarter of these fixtures contains only the paper and divider strokes.
    private func separators(in content: some View) throws -> [CGFloat] {
        let bounds = CGRect(x: 0, y: 0, width: 360, height: 540)
        let root = content
            .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
            .background(Color.white)
            .environment(\.colorScheme, .light)
        let view = NSHostingView(rootView: root)
        view.frame = bounds
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: bounds))
        view.cacheDisplay(in: bounds, to: bitmap)
        let x = bitmap.pixelsWide * 3 / 4
        // AppKit may allocate multiple bitmap pixels per point even when
        // an unattached host reports a 1x display scale.
        var strokes: [CGFloat] = []
        var inStroke = false
        for y in 0..<bitmap.pixelsHigh {
            guard let ink = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                  ink.redComponent < 0.98 else {
                inStroke = false
                continue
            }
            if !inStroke { strokes.append(0) }
            strokes[strokes.count - 1] += 1 - ink.redComponent
            inStroke = true
        }
        return strokes
    }
}
