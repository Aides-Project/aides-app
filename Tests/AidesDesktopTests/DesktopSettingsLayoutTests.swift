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
