import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopPickerTests {
    @Test func allTextUsesRegularInterfaceMetrics() {
        let model = DesktopPickerItem(DesktopOption(1, "Choose a local model", systemImage: "desktopcomputer",
                                                    detail: "本地模型"))
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark, increased: true)
                var previousWidth: CGFloat = 0
                for size in [11, 13, 20] {
                    let type = DesktopTypography(ui: size, code: 26, content: 28)
                    let style = DesktopPickerStyle(palette: palette, typography: type, rtl: false)
                    #expect(style.font == NSFont.systemFont(ofSize: CGFloat(size), weight: .regular))
                    #expect(style.detailFont == NSFont.systemFont(ofSize: type.pointSize(for: .callout), weight: .regular))
                    #expect(style.rowHeight(model) > style.triggerHeight + style.detailFont.pointSize)
                    let width = style.idealWidth(model, trigger: true)
                    #expect(width > previousWidth)
                    previousWidth = width
                    if size == 13 { #expect(style.triggerHeight == 32) }
                }
            }
        }
    }

    @Test func optionalValuesAreSelectableAndTitlesAreNotIDs() {
        let none = DesktopPickerItem(DesktopOption<Int?>(nil, "System"))
        let sameTitle = DesktopPickerItem(DesktopOption<Int?>(2, "System"))
        let localized = DesktopPickerItem(DesktopOption<Int?>(nil, "跟随系统", disabled: true))
        #expect(none.id == AnyHashable(Optional<Int>.none))
        #expect(none.id != sameTitle.id)
        #expect(none.id == localized.id)
        #expect(none != localized)
    }

    @Test func panelFlipsClampsAndMirrorsTrailingAlignment() {
        let window = CGRect(x: -900, y: 80, width: 800, height: 560)
        let screen = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        func panel(_ anchor: CGRect, rtl: Bool = false) -> CGRect {
            DesktopPickerStyle.panelFrame(anchor: anchor, window: window, screen: screen,
                                          desired: CGSize(width: 260, height: 288), rtl: rtl)
        }
        let upper = CGRect(x: -510, y: 510, width: 160, height: 32)
        #expect(panel(upper).maxY == upper.minY - 6)
        #expect(panel(upper).maxX == upper.maxX)
        #expect(panel(upper, rtl: true).minX == upper.minX)
        let lower = CGRect(x: -886, y: 90, width: 160, height: 32)
        #expect(panel(lower).minY == lower.maxY + 6)
        #expect(panel(lower).minX == window.minX + 8)
        let middle = CGRect(x: -312, y: 340, width: 160, height: 32)
        let constrained = panel(middle, rtl: true)
        #expect(constrained.maxX == window.maxX - 8)
        #expect(constrained.height < 288)
        #expect(window.contains(constrained))
        #expect(!constrained.intersects(middle))
    }

    @Test func tinySheetCanUseScreenSpace() {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let sheet = CGRect(x: 20, y: 500, width: 140, height: 110)
        let anchor = CGRect(x: 25, y: 520, width: 120, height: 35)
        let panel = DesktopPickerStyle.panelFrame(anchor: anchor, window: sheet, screen: screen,
                                                  desired: CGSize(width: 230, height: 280), rtl: false)
        #expect(panel.width == 230)
        #expect(panel.maxY == anchor.minY - 6)
        #expect(screen.contains(panel))
        #expect(!sheet.contains(panel))
    }
}
