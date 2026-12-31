import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct DesktopPaletteTests {
    typealias RGB = DesktopPalette.RGB

    // Measure the colors handed to SwiftUI after compositing, not the accent
    // swatch. A transparent output would invalidate these measurements.
    private func resolved(_ color: Color) -> RGB {
        let value = color.resolve(in: EnvironmentValues())
        #expect(value.opacity == 1)
        return RGB(Double(value.red), Double(value.green), Double(value.blue))
    }

    @Test func controlContrast() {
        let accents = [RGB(0.36, 0.72, 0.27), RGB(0, 0.48, 1), RGB(1, 0.81, 0), RGB(0.68, 0.32, 0.87),
                       RGB(1, 0.22, 0.18), RGB(0.5, 0.5, 0.52)]
        var minText = 21.0, minFocus = 21.0
        for accent in accents {
            for flags in 0..<8 {
                let palette = DesktopPalette(accent: accent, dark: flags & 1 != 0,
                                             active: flags & 2 != 0, increased: flags & 4 != 0)
                var pairs = [palette.bubble, palette.selection, palette.hover]
                for state in 0..<32 {
                    pairs.append(palette.action(hovered: state & 1 != 0, pressed: state & 2 != 0,
                                                prominent: state & 4 != 0, destructive: state & 8 != 0,
                                                isDefault: state & 16 != 0))
                }
                for pair in pairs {
                    let ratio = resolved(pair.foreground).contrast(with: resolved(pair.background))
                    #expect(ratio >= 4.5)
                    minText = min(minText, ratio)
                }
                for fill in [palette.surface, palette.selection.fill, palette.bubble.fill, palette.hover.fill] {
                    let ratio = resolved(palette.focus).contrast(with: fill)
                    #expect(ratio >= 3)
                    #expect(resolved(palette.link).contrast(with: fill) >= 4.5)
                    for color in [palette.warning, palette.addition, palette.deletion] {
                        #expect(resolved(color).contrast(with: fill) >= 4.5)
                    }
                    minFocus = min(minFocus, ratio)
                }
                let disabled = palette.action(enabled: false)
                #expect(disabled == palette.action(hovered: true, pressed: true, enabled: false, destructive: true))
                #expect(disabled.ink.contrast(with: disabled.fill) >= 3)
                #expect(disabled != palette.action())
            }
        }
        print("Desktop palette minimum contrast: text \(minText), focus \(minFocus)")
    }

    @Test func accentChangesAffectAllRoles() {
        let a = DesktopPalette(accent: RGB(0, 0.5, 1), dark: false)
        let b = DesktopPalette(accent: RGB(0.4, 0.7, 0.1), dark: false)
        #expect(a.action() != b.action())
        #expect(a.focus != b.focus)
        #expect(a.bubble != b.bubble)
        #expect(a.selection != b.selection)
        #expect(a.action(enabled: false) == b.action(enabled: false))
        #expect(a.action(destructive: true) == b.action(destructive: true))
        #expect(a.action().fill != a.action(hovered: true).fill)
        #expect(a.action(hovered: true).fill != a.action(pressed: true).fill)
    }

    @Test func changingTheAccentAndAppearanceRefreshesTheSameEnvironment() {
        var values = EnvironmentValues()
        for scheme in [ColorScheme.light, .dark] {
            values.colorScheme = scheme
            values.desktopAccent = DesktopAccent(.yellow)
            let yellow = values.desktopPalette
            values.desktopAccent = DesktopAccent(.blue)
            let blue = values.desktopPalette
            #expect(blue.dark == (scheme == .dark))
            #expect(blue.selection != yellow.selection)
            #expect(blue.action() != yellow.action())
            #expect(blue.bubble != yellow.bubble)
        }
    }

    @MainActor
    @Test func accentAndSelectionLoseSaturationAndRecoverWhenTheWindowReactivates() {
        func chroma(_ color: RGB) -> Double {
            max(color.r, color.g, color.b) - min(color.r, color.g, color.b)
        }
        var values = EnvironmentValues()
        let themes = DesktopTheme.allCases.map(DesktopAccent.init(theme:))
        for accent in themes + [DesktopAccent(.purple)] {
            values.desktopAccent = accent
            for scheme in [ColorScheme.light, .dark] {
                values.colorScheme = scheme
                values.appearsActive = true
                let active = values.desktopPalette
                values.appearsActive = false
                let inactive = values.desktopPalette
                #expect(chroma(inactive.accent) < chroma(active.accent))
                #expect(chroma(inactive.selection.fill) < chroma(active.selection.fill))
                #expect(inactive.action() != active.action())
                #expect(inactive.bubble != active.bubble)
                #expect(inactive.action(destructive: true) == active.action(destructive: true))
                #expect(inactive.text == active.text)
                #expect(inactive.surface == active.surface)
                #expect(ChatPaper(palette: inactive) == ChatPaper(palette: active))
                values.appearsActive = true
                #expect(values.desktopPalette == active)
            }
        }
    }

    @Test func workspaceBackgroundsAreOpaqueAndAdaptToAppearance() {
        for surface in [DesktopSurface.sidebar(in:), DesktopSurface.chat(in:)] {
            let light = resolved(surface(.light))
            let dark = resolved(surface(.dark))
            #expect(light.contrast(with: dark) > 7)
        }
    }

    @Test func customSurfacesUseThePalette() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/AidesDesktop")
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where url.pathExtension == "swift" && url.lastPathComponent != "DesktopPalette.swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            for token in [".controlAccentColor", ".accentColor", ".borderedProminent", ".background(.tint"] {
                #expect(!source.contains(token), "Review \(token) in \(url.lastPathComponent)")
            }
        }
    }
}
