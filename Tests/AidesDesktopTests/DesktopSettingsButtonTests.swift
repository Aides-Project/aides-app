import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopSettingsButtonTests {
    /// In a sheet the presenting window's button style is unavailable.
    /// Check the color the user actually sees, including Form's section proxy.
    @Test func presentedSettingsKeepThemedButtons() throws {
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark)
                let root = VStack(alignment: .leading, spacing: 0) {
                    DesktopSettingsGroups { button }
                    DesktopSettingsGroup { button }
                    SettingsActions { button }
                    button.desktopModalCard(in: dark ? .dark : .light)
                        .padding(.vertical, 30) // isolate the modal's shadow
                    Form { Section { button } }.formStyle(.desktopSettings)
                }
                .frame(width: 240, height: 240, alignment: .topLeading)
                .background(palette.surface.color)
                .buttonStyle(.automatic)
                .environment(\.desktopAccent, DesktopAccent(theme: theme))
                .environment(\.colorScheme, dark ? .dark : .light)

                let bitmap = try render(root)
                for (row, y) in [14, 42, 70, 128, 210].enumerated() {
                    let fill = try color(bitmap, x: 36, y: y)
                    let expected = palette.action(prominent: false).fill
                    #expect(abs(fill.r - expected.r) < 0.015 && abs(fill.g - expected.g) < 0.015
                            && abs(fill.b - expected.b) < 0.015, "row \(row), \(theme), dark = \(dark)")
                }
            }
        }
    }

    @Test func managementSheetRestoresTheStyleOutsideSettingsGroups() throws {
        let palette = DesktopTheme.study.palette(dark: false)
        let root = destructiveButton
            .managementSheetSize(.init(width: 240, height: 240))
            .background(palette.surface.color)
            .buttonStyle(.automatic)
            .environment(\.desktopAccent, DesktopAccent(theme: .study))
            .environment(\.colorScheme, .light)
        let actual = try color(render(root), x: 120, y: 120)
        let expected = palette.action(prominent: false, destructive: true).ink
        #expect(abs(actual.r - expected.r) < 0.015 && abs(actual.g - expected.g) < 0.015
                && abs(actual.b - expected.b) < 0.015)
    }

    @Test func primaryDestructiveAndDisabledRolesKeepTheirOwnColors() throws {
        for dark in [false, true] {
            let palette = DesktopTheme.study.palette(dark: dark)
            let root = SettingsActions {
                button.buttonStyle(.desktopFlatProminent)
                destructiveButton
                button.disabled(true)
            }
            .frame(width: 240, height: 240, alignment: .topLeading)
            .background(palette.surface.color)
            .environment(\.desktopAccent, DesktopAccent(theme: .study))
            .environment(\.colorScheme, dark ? .dark : .light)
            let bitmap = try render(root)
            for (y, expected) in [(14, palette.action().fill),
                                  (50, palette.action(prominent: false, destructive: true).ink),
                                  (86, palette.action(enabled: false).fill)] {
                let actual = try color(bitmap, x: 36, y: y)
                #expect(abs(actual.r - expected.r) < 0.015 && abs(actual.g - expected.g) < 0.015
                        && abs(actual.b - expected.b) < 0.015, "y \(y), dark = \(dark)")
            }
        }
    }

    @Test func innerStylesAndControlSizesSurviveDefaultStyling() {
        for ui in [13, 20] {
            let type = DesktopTypography(ui: ui)
            func height(_ child: some View) -> CGFloat {
                let root = SettingsActions { child }
                    .environment(\.desktopTypography, type)
                    .frame(width: 240)
                return NSHostingView(rootView: root).fittingSize.height
            }
            #expect(height(button) == type.controlHeight(28))
            #expect(height(button.controlSize(.small)) == type.controlHeight(24))
            #expect(height(button.buttonStyle(.plain)) == 10)
            #expect(height(button.desktopLink()) == 10)
            #expect(height(button.buttonStyle(DesktopIconButtonStyle())) == type.controlHeight(32))
            let toggle = Toggle("On", isOn: .constant(true)).toggleStyle(.switch)
            #expect(height(toggle) == NSHostingView(rootView: toggle).fittingSize.height)
        }
    }

    @Test func toolbarAddsScopeOnlyWhileTheSidebarIsHidden() throws {
        func heading(compact: Bool, context: String?) throws -> Data {
            let root = ManagementToolbar(compact: compact, title: "Memory & Instructions",
                                         showSidebar: {}, done: {}, back: {}, forward: {},
                                         canBack: false, canForward: false, identifier: "context-settings",
                                         contextTitle: context)
                .environment(\.desktopTypography, DesktopTypography(ui: 20))
                .frame(width: compact ? 420 : 650, height: 110)
            return try #require(render(root).representation(using: .png, properties: [:]))
        }

        for compact in [false, true] {
            let original = try heading(compact: compact, context: nil)
            #expect(try heading(compact: compact, context: "") == original)
            let scoped = try heading(compact: compact, context: "Coding 研发")
            #expect((scoped != original) == compact)
        }
    }

    private var button: some View {
        Button {} label: { Color.clear.frame(width: 56, height: 10) }
    }

    // Sample an opaque foreground so similar neutral fills can't mask a
    // regression to a system button on a different macOS appearance.
    private var destructiveButton: some View {
        Button(role: .destructive) {} label: {
            Rectangle().frame(width: 56, height: 10)
        }
    }

    private func render(_ content: some View) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: content)
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    private func color(_ image: NSBitmapImageRep, x: Int, y: Int) throws -> DesktopPalette.RGB {
        let point = try #require(image.colorAt(x: x * image.pixelsWide / 240,
                                              y: y * image.pixelsHigh / 240)?.usingColorSpace(.sRGB))
        return .init(point.redComponent, point.greenComponent, point.blueComponent)
    }
}
