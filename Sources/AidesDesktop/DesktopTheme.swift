import Foundation

/// A local color family, independent of the light/dark appearance preference.
/// The raw values are storage identifiers and never double as display labels.
enum DesktopTheme: String, CaseIterable, Identifiable, Sendable {
    case sunlitIsle, blueprint, study

    static let preferenceKey = "aides.theme"
    var id: Self { self }
    var title: String { title(in: DesktopLocalization.shared.language) }

    func title(in language: AppLanguage) -> String {
        switch self {
        case .sunlitIsle: L10n.text("Sunlit Isle", id: "theme.sunlitIsle", language: language)
        case .blueprint: L10n.text("Blueprint", id: "theme.blueprint", language: language)
        case .study: L10n.text("Study", id: "theme.study", language: language)
        }
    }

    func palette(dark: Bool, increased: Bool = false) -> DesktopPalette {
        DesktopPalette(theme: self, dark: dark, increased: increased)
    }

    struct Swatches {
        let surface, sidebar, text, secondary, shade, accent, link, selection, edge, focus, glyph: DesktopPalette.RGB
    }

    func swatches(dark: Bool) -> Swatches {
        func color(_ light: UInt32, _ night: UInt32) -> DesktopPalette.RGB {
            let rgb = dark ? night : light
            return .init(Double(rgb >> 16) / 255, Double((rgb >> 8) & 255) / 255, Double(rgb & 255) / 255)
        }
        switch self {
        case .sunlitIsle:
            return Swatches(
                surface: color(0xffffff, 0x152121), sidebar: color(0xedf7f4, 0x122928),
                text: color(0x142629, 0xf3fbf9), secondary: color(0x506a68, 0xb3ccc7),
                shade: color(0xeff9f6, 0x203732), accent: color(0x008c78, 0x61e0c5),
                link: color(0x006b5a, 0x78e9d0), selection: color(0xc6eee3, 0x19493f),
                edge: color(0xd9eae5, 0x334744), focus: color(0x008575, 0x83ebd4),
                glyph: color(0x2b5e55, 0xb3d8cf)
            )
        case .blueprint:
            return Swatches(
                surface: color(0xffffff, 0x161b29), sidebar: color(0xf1f5ff, 0x141e33),
                text: color(0x161923, 0xf0f5ff), secondary: color(0x51627e, 0xb7c6e4),
                shade: color(0xeff4ff, 0x263454), accent: color(0x3564ef, 0x90b5ff),
                link: color(0x164dc5, 0xa9c5ff), selection: color(0xd7e6ff, 0x27417b),
                edge: color(0xdbe4f5, 0x364564), focus: color(0x2c62df, 0x96baff),
                glyph: color(0x345187, 0xb2c8f3)
            )
        case .study:
            return Swatches(
                surface: color(0xfffaf1, 0x251f19), sidebar: color(0xfaf1e2, 0x2b2119),
                text: color(0x31241c, 0xfff6e7), secondary: color(0x735b49, 0xd7bfaa),
                shade: color(0xf9ecdc, 0x403024), accent: color(0xcf4b24, 0xffa46a),
                link: color(0x994019, 0xffb282), selection: color(0xffdfbf, 0x653921),
                edge: color(0xeadcca, 0x4d4033), focus: color(0xba521e, 0xffa269),
                glyph: color(0x784c2b, 0xe3c19e)
            )
        }
    }
}
