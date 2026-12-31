import AppKit
import SwiftUI

/// All mixes are opaque sRGB. The same resolved pair is used for drawing and
/// contrast checks, even on materials or over the chat paper.
struct DesktopPalette: Equatable, Sendable {
    struct RGB: Equatable, Sendable {
        let r, g, b: Double

        init(_ r: Double, _ g: Double, _ b: Double) {
            self.r = min(1, max(0, r))
            self.g = min(1, max(0, g))
            self.b = min(1, max(0, b))
        }

        var color: Color { Color(.sRGB, red: r, green: g, blue: b) }

        func mix(_ other: RGB, _ fraction: Double) -> RGB {
            RGB(r + fraction * (other.r - r), g + fraction * (other.g - g), b + fraction * (other.b - b))
        }

        /// Use the original neutral accent for background windows. Theme
        /// swatches like a pale selection need to keep their own brightness.
        fileprivate func windowTint(active: Bool, accent: Bool = false) -> RGB {
            guard !active else { return self }
            let gray = r * 0.2126 + g * 0.7152 + b * 0.0722
            return mix(accent ? RGB(0.48, 0.48, 0.50) : RGB(gray, gray, gray), 0.72)
        }

        private var luminance: Double {
            func linear(_ c: Double) -> Double {
                c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return linear(r) * 0.2126 + linear(g) * 0.7152 + linear(b) * 0.0722
        }

        func contrast(with other: RGB) -> Double {
            let a = luminance + 0.05, b = other.luminance + 0.05
            return max(a, b) / min(a, b)
        }
    }

    struct Pair: Equatable, Sendable {
        let ink, fill: RGB
        var foreground: Color { ink.color }
        var background: Color { fill.color }
    }

    let theme: DesktopTheme
    let surface, accent, text, sidebar, shade, edge, glyph: RGB
    private let secondarySeed, focusSeed, linkSeed, selectionFill: RGB
    var chat: RGB { surface }
    let increased: Bool
    let dark: Bool

    init(theme: DesktopTheme, dark: Bool, active: Bool = true, increased: Bool = false) {
        let colors = theme.swatches(dark: dark)
        self.theme = theme
        self.dark = dark
        self.increased = increased
        surface = colors.surface
        sidebar = colors.sidebar.windowTint(active: active)
        text = colors.text
        secondarySeed = colors.secondary
        accent = colors.accent.windowTint(active: active, accent: true)
        selectionFill = colors.selection.windowTint(active: active)
        shade = colors.shade.windowTint(active: active)
        edge = increased ? colors.surface.mix(colors.text, 0.55) : colors.edge.windowTint(active: active)
        glyph = colors.glyph.windowTint(active: active)
        linkSeed = colors.link.windowTint(active: active)
        focusSeed = colors.focus.windowTint(active: active)
    }

    // Explicit accent injection for stand-alone renderers and their tests.
    init(accent: RGB, dark: Bool, active: Bool = true, increased: Bool = false) {
        theme = .sunlitIsle
        self.dark = dark
        self.increased = increased
        surface = dark ? RGB(0.10, 0.10, 0.11) : RGB(1, 1, 1)
        text = dark ? RGB(0.97, 0.97, 0.98) : RGB(0.10, 0.10, 0.11)
        self.accent = accent.windowTint(active: active, accent: true)
        sidebar = surface.mix(text, 0.05)
        shade = sidebar
        edge = surface.mix(text, increased ? 0.55 : 0.14)
        secondarySeed = surface.mix(text, 0.65)
        glyph = text
        linkSeed = self.accent
        focusSeed = self.accent
        selectionFill = surface.mix(self.accent, increased ? 0.18 : 0.16)
    }

    func readable(_ hue: RGB, on fill: RGB, target: Double, minimumMix: Double) -> RGB {
        let end = dark ? RGB(1, 1, 1) : RGB(0, 0, 0)
        var ink = hue.mix(end, minimumMix)
        if ink.contrast(with: fill) >= target { return ink }
        var low = minimumMix, high = 1.0
        for _ in 0..<8 {
            let fraction = (low + high) / 2
            ink = hue.mix(end, fraction)
            if ink.contrast(with: fill) < target { low = fraction } else { high = fraction }
        }
        return hue.mix(end, high)
    }

    var bubble: Pair { Pair(ink: text, fill: surface.mix(accent, dark ? 0.105 : 0.08)) }
    var hover: Pair { Pair(ink: text, fill: surface.mix(accent, 0.085)) }
    var selection: Pair { Pair(ink: text, fill: selectionFill) }
    // Selection is the lowest-contrast surface underneath these shared roles.
    var secondary: RGB { increased ? text : readable(secondarySeed, on: selectionFill, target: 4.55, minimumMix: 0) }
    var focus: Color { readable(focusSeed, on: selectionFill, target: increased ? 4.6 : 3.1, minimumMix: 0).color }
    var link: Color { readable(linkSeed, on: selectionFill, target: increased ? 7 : 4.6, minimumMix: 0).color }
    private var red: RGB { RGB(0.98, 0.16, 0.18) }
    var warning: Color { readable(RGB(1, 0.46, 0), on: selection.fill, target: 4.8, minimumMix: 0.2).color }
    var deletion: Color { readable(red, on: selection.fill, target: 4.8, minimumMix: 0.18).color }
    var addition: Color { readable(RGB(0.08, 0.72, 0.26), on: selection.fill, target: 4.8, minimumMix: 0.18).color }

    func action(hovered: Bool = false, pressed: Bool = false, enabled: Bool = true,
                prominent: Bool = true, destructive: Bool = false, isDefault: Bool = false) -> Pair {
        guard enabled else { return Pair(ink: surface.mix(text, increased ? 0.68 : 0.55), fill: surface.mix(text, 0.05)) }
        let hue = destructive ? red : accent
        let strong = prominent || isDefault
        let amount = pressed ? 0.36 : hovered ? 0.30 : isDefault ? 0.26 : 0.23
        let fill = strong ? surface.mix(hue, dark ? amount * 0.87 : amount)
                          : surface.mix(text, pressed ? 0.16 : hovered ? 0.12 : 0.075)
        let ink = strong || destructive
            ? readable(hue, on: fill, target: increased ? 7 : 5.1, minimumMix: dark ? 0.48 : 0.44)
            : text
        return Pair(ink: ink, fill: fill)
    }
}

/// Resolve both variants for sheets and detached chart renderers which
/// may have a different color scheme from their parent window.
struct DesktopAccent: Equatable, Sendable {
    let light, dark: DesktopPalette.RGB
    let theme: DesktopTheme?

    init(theme: DesktopTheme) {
        self.theme = theme
        light = theme.swatches(dark: false).accent
        dark = theme.swatches(dark: true).accent
    }

    init(_ color: Color = Color(nsColor: .controlAccentColor)) {
        func variant(_ scheme: ColorScheme) -> DesktopPalette.RGB {
            var values = EnvironmentValues()
            values.colorScheme = scheme
            let resolved = color.resolve(in: values)
            return .init(Double(resolved.red), Double(resolved.green), Double(resolved.blue))
        }
        theme = nil
        light = variant(.light)
        dark = variant(.dark)
    }
}

extension EnvironmentValues {
    @Entry var desktopAccent = DesktopAccent(theme: .sunlitIsle)

    // A sheet and its parent can have different activation states.
    var desktopPalette: DesktopPalette {
        let dark = colorScheme == .dark
        if let theme = desktopAccent.theme {
            return DesktopPalette(theme: theme, dark: dark, active: appearsActive,
                                  increased: colorSchemeContrast == .increased)
        }
        return DesktopPalette(accent: dark ? desktopAccent.dark : desktopAccent.light,
                              dark: dark, active: appearsActive, increased: colorSchemeContrast == .increased)
    }
}

private struct DesktopColors: ViewModifier {
    @AppStorage(DesktopTheme.preferenceKey) private var theme = DesktopTheme.sunlitIsle

    func body(content: Content) -> some View {
        content
            // Automatic buttons and dividers use a second foreground style
            // as their fill. Apply DesktopSecondary only to the labels needing it.
            .foregroundStyle(DesktopInk())
            .environment(\.desktopAccent, DesktopAccent(theme: theme))
    }
}

private struct DesktopInk: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color { environment.desktopPalette.text.color }
}

struct DesktopSecondary: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color { environment.desktopPalette.secondary.color }
}

struct DesktopWarning: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color { environment.desktopPalette.warning }
}

extension View {
    func desktopColors() -> some View { modifier(DesktopColors()) }
}
