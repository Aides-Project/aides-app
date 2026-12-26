import SwiftUI

struct DesktopTypography: Equatable, Sendable {
    static let uiKey = "aides.fontSize.interface"
    static let codeKey = "aides.fontSize.code"
    // Keep the on-disk key so existing font preferences survive the expanded setting.
    static let contentKey = "aides.fontSize.reply"

    static let defaultUISize = 13
    static let defaultCodeSize = 13
    static let defaultContentSize = 16

    static let uiRange = 11...20
    static let codeRange = 10...26
    static let contentRange = 11...28

    let uiSize: CGFloat
    let codeSize: CGFloat
    let contentSize: CGFloat

    init(ui: Int = defaultUISize, code: Int = defaultCodeSize, content: Int = defaultContentSize) {
        uiSize = CGFloat(min(max(ui, Self.uiRange.lowerBound), Self.uiRange.upperBound))
        codeSize = CGFloat(min(max(code, Self.codeRange.lowerBound), Self.codeRange.upperBound))
        contentSize = CGFloat(min(max(content, Self.contentRange.lowerBound), Self.contentRange.upperBound))
    }

    /// Preserve default hit targets at small text sizes and grow them with
    /// the interface font, independently of reading and code preferences.
    func controlHeight(_ baseline: CGFloat) -> CGFloat {
        baseline + max(0, uiSize - CGFloat(Self.defaultUISize))
    }

    enum UIStyle {
        case largeTitle, title2, title3, headline, body, callout, caption, caption2
        case sidebar, sidebarGroup
    }

    func pointSize(for style: UIStyle) -> CGFloat {
        switch style {
        case .largeTitle: uiSize + 13
        case .title2: uiSize + 7
        case .title3: uiSize + 2
        case .headline, .body: uiSize
        case .callout: uiSize - 1
        case .caption: uiSize - 2
        case .caption2: uiSize - 3
        case .sidebar: max(11, (uiSize * 0.9).rounded())
        case .sidebarGroup: pointSize(for: .sidebar) - 1
        }
    }

    func uiFont(_ style: UIStyle, weight: Font.Weight? = nil, design: Font.Design = .default) -> Font {
        .system(
            size: pointSize(for: style),
            weight: weight ?? (style == .headline ? .semibold : .regular),
            design: design
        )
    }
}

private struct DesktopTypographyKey: EnvironmentKey {
    static let defaultValue = DesktopTypography()
}

extension EnvironmentValues {
    var desktopTypography: DesktopTypography {
        get { self[DesktopTypographyKey.self] }
        set { self[DesktopTypographyKey.self] = newValue }
    }
}

extension View {
    func desktopCodeFont(weight: Font.Weight = .regular) -> some View {
        modifier(DesktopReadingFontModifier(code: true, weight: weight))
    }

    func desktopContentFont() -> some View {
        modifier(DesktopReadingFontModifier(code: false, weight: .regular))
    }

    func desktopUIFont(
        _ style: DesktopTypography.UIStyle,
        weight: Font.Weight? = nil,
        design: Font.Design = .default,
        monospacedDigit: Bool = false
    ) -> some View {
        modifier(DesktopUIFontModifier(style: style, weight: weight, design: design, monospacedDigit: monospacedDigit))
    }
}

private struct DesktopUIFontModifier: ViewModifier {
    @Environment(\.desktopTypography) private var typography

    let style: DesktopTypography.UIStyle
    let weight: Font.Weight?
    let design: Font.Design
    let monospacedDigit: Bool

    func body(content: Content) -> some View {
        let font = typography.uiFont(style, weight: weight, design: design)
        content.font(monospacedDigit ? font.monospacedDigit() : font)
    }
}

private struct DesktopReadingFontModifier: ViewModifier {
    @Environment(\.desktopTypography) private var typography
    let code: Bool
    let weight: Font.Weight

    func body(content: Content) -> some View {
        content.font(.system(size: code ? typography.codeSize : typography.contentSize,
                             weight: weight, design: code ? .monospaced : .default))
    }
}
