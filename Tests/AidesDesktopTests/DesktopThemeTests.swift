import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct DesktopThemeTests {
    @MainActor
    @Test func existingAppearanceAndFontsSurviveThemeSelectionAndReopening() throws {
        let suite = "AidesDesktopTests.theme.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sizes = [DesktopTypography.uiKey: 18, DesktopTypography.contentKey: 21, DesktopTypography.codeKey: 14]
        for (key, value) in sizes { defaults.set(value, forKey: key) }
        for mode in DesktopAppearance.allCases {
            defaults.set(mode.rawValue, forKey: "aides.appearance")
            defaults.removeObject(forKey: DesktopTheme.preferenceKey)
            func theme(in store: UserDefaults) -> AppStorage<DesktopTheme> {
                AppStorage(wrappedValue: DesktopTheme.sunlitIsle, DesktopTheme.preferenceKey, store: store)
            }
            #expect(theme(in: defaults).wrappedValue == .sunlitIsle)
            defaults.set("unknown-theme", forKey: DesktopTheme.preferenceKey)
            #expect(theme(in: defaults).wrappedValue == .sunlitIsle)
            for choice in DesktopTheme.allCases {
                theme(in: defaults).wrappedValue = choice
                let reopened = try #require(UserDefaults(suiteName: suite))
                #expect(theme(in: reopened).wrappedValue == choice)
                #expect(reopened.string(forKey: "aides.appearance") == mode.rawValue)
                for (key, value) in sizes { #expect(reopened.integer(forKey: key) == value) }
            }
        }
    }

    @Test func familiesResolveInPlaceForEachColorModeAndLanguage() {
        #expect(DesktopTheme.preferenceKey == "aides.theme")
        let choices = DesktopTheme.allCases
        #expect(choices.map { $0.title(in: .english) } == ["Sunlit Isle", "Blueprint", "Study"])
        #expect(choices.map { $0.title(in: .simplifiedChinese) } == ["晴屿", "蓝图", "书房"])
        var values = EnvironmentValues()
        for mode in DesktopAppearance.allCases {
            for system in [ColorScheme.light, .dark] {
                values.colorScheme = mode.colorScheme ?? system
                for theme in choices {
                    values.desktopAccent = DesktopAccent(theme: theme)
                    let palette = values.desktopPalette
                    #expect(palette.theme == theme)
                    #expect(palette.dark == (values.colorScheme == .dark))
                    #expect(palette.accent == (palette.dark ? values.desktopAccent.dark : values.desktopAccent.light))
                    #expect(palette.surface != palette.sidebar)
                }
            }
        }
    }

    @Test func allThemeRolesAndControlStatesMeetContrastTargets() {
        func resolve(_ color: Color) -> DesktopPalette.RGB {
            let value = color.resolve(in: EnvironmentValues())
            #expect(value.opacity == 1)
            return .init(Double(value.red), Double(value.green), Double(value.blue))
        }
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                for increased in [false, true] {
                    let p = theme.palette(dark: dark, increased: increased)
                    for fill in [p.surface, p.sidebar, p.shade, p.selection.fill, p.hover.fill, p.bubble.fill] {
                        for ink in [p.text.color, p.secondary.color, p.link, p.warning, p.deletion, p.addition] {
                            #expect(resolve(ink).contrast(with: fill) >= 4.5)
                        }
                        #expect(resolve(p.focus).contrast(with: fill) >= (increased ? 4.5 : 3))
                        #expect(resolve(p.glyph.color).contrast(with: fill) >= 3)
                    }
                    for flags in 0..<32 {
                        let pair = p.action(hovered: flags & 1 != 0, pressed: flags & 2 != 0,
                                            prominent: flags & 4 != 0, destructive: flags & 8 != 0,
                                            isDefault: flags & 16 != 0)
                        #expect(resolve(pair.foreground).contrast(with: resolve(pair.background)) >= 4.5)
                    }
                    let disabled = p.action(enabled: false)
                    #expect(disabled == p.action(hovered: true, pressed: true, enabled: false))
                    #expect(disabled.ink.contrast(with: disabled.fill) >= 3)
                }
            }
        }
    }

    @Test func hitTargetsRespectInterfaceSizeOnly() {
        #expect(DesktopTypography(ui: 11).controlHeight(28) == 28)
        #expect(DesktopTypography().controlHeight(28) == 28)
        #expect(DesktopTypography(ui: 20).controlHeight(28) == 35)
        #expect(DesktopTypography(ui: 20, code: 26, content: 28).controlHeight(28) == 35)
    }
}
