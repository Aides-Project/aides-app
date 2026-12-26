import SwiftUI

struct DesktopColorMode: View {
    @Binding var selection: DesktopAppearance
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var type
    @Environment(\.layoutDirection) private var direction
    @FocusState private var focused: DesktopAppearance?
    @ViewState private var hovered: DesktopAppearance?
    private let localization = DesktopLocalization.shared

    var body: some View {
        let title = L10n.lookup("Color mode", language: localization.language)
        SettingsPairLayout(labelWidthLimit: type.uiSize * 15) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).desktopUIFont(.body)
                Text(L10n.lookup("Use light or dark colors, or follow your system setting.", language: localization.language))
                    .desktopUIFont(.callout)
                    .foregroundStyle(palette.secondary.color)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                ForEach(DesktopAppearance.allCases) { mode in
                    button(mode)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
            .accessibilityValue(selection.label(in: localization.language))
            .accessibilityIdentifier("settings-color-mode")
        }
    }

    private func button(_ mode: DesktopAppearance) -> some View {
        let label = mode.label(in: localization.language)
        let selected = mode == selection
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let stroke = selected ? palette.text.color : hovered == mode ? palette.focus : palette.edge.color
        return Button {
            focused = mode
            selection = mode
        } label: {
            ColorModePreview(mode: mode, theme: palette.theme, increased: palette.increased)
                .aspectRatio(4 / 3, contentMode: .fit)
                .frame(idealWidth: 80, maxWidth: 80)
                .clipShape(shape)
                .overlay { shape.strokeBorder(palette.surface.color, lineWidth: selected ? 3 : 0) }
                .overlay { shape.strokeBorder(stroke, lineWidth: selected ? 2 : 1) }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(true)
        .focused($focused, equals: mode)
        .onHover { inside in
            if inside { hovered = mode }
            else if hovered == mode { hovered = nil }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end, .return, .space]) { press in
            guard press.modifiers.intersection([.command, .option, .control]).isEmpty,
                  let next = mode.destination(for: press.key, direction: direction) else { return .ignored }
            focused = next
            selection = next
            return .handled
        }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings-color-mode-" + mode.rawValue)
    }
}

extension DesktopAppearance {
    func destination(for key: KeyEquivalent, direction: LayoutDirection) -> Self? {
        let modes = Self.allCases
        guard let index = modes.firstIndex(of: self) else { return nil }
        let step: Int
        switch key {
        case .home: return modes.first
        case .end: return modes.last
        case .space, .return: return self
        case .leftArrow: step = direction == .rightToLeft ? 1 : -1
        case .rightArrow: step = direction == .rightToLeft ? -1 : 1
        case .upArrow: step = -1
        case .downArrow: step = 1
        default: return nil
        }
        return modes[(index + step + modes.count) % modes.count]
    }
}

private struct ColorModePreview: View {
    let mode: DesktopAppearance
    let theme: DesktopTheme
    let increased: Bool

    var body: some View {
        Canvas { context, size in
            // Both halves use the same window geometry even in right-to-left layouts.
            context.scaleBy(x: size.width / 80, y: size.height / 60)
            if mode != .dark { draw(context, dark: false) }
            if mode == .system { context.clip(to: Path(CGRect(x: 40, y: 0, width: 40, height: 60))) }
            if mode != .light { draw(context, dark: true) }
        }
        .accessibilityHidden(true)
    }

    private func draw(_ context: GraphicsContext, dark: Bool) {
        let colors = theme.palette(dark: dark, increased: increased)
        let text = colors.surface.mix(colors.text, increased ? 0.55 : 0.24)
        let sidebar = colors.sidebar.mix(colors.text, 0.08)
        func fill(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
                  _ radius: CGFloat, _ color: DesktopPalette.RGB) {
            context.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h),
                              cornerRadius: radius), with: .color(color.color))
        }
        fill(0, 0, 80, 60, 0, colors.surface.mix(colors.text, 0.06))
        let frame = Path(roundedRect: CGRect(x: 8, y: 8, width: 64, height: 44), cornerRadius: 5)
        context.fill(frame, with: .color(colors.surface.color))
        var navigation = context
        navigation.clip(to: frame)
        navigation.fill(Path(CGRect(x: 8, y: 8, width: 15, height: 44)), with: .color(sidebar.color))
        context.stroke(frame, with: .color(colors.edge.color), lineWidth: 0.7)
        fill(11, 15, 9, 2, 1, text)
        fill(11, 22, 7, 2, 1, text)
        fill(42, 14, 25, 3.5, 2, colors.accent)
        fill(29, 24, 36, 2.5, 1.25, text)
        fill(29, 30, 25, 2.5, 1.25, text)
        fill(29, 39, 39, 9, 4, colors.surface.mix(colors.text, 0.1))
        fill(61, 41, 5, 5, 2.5, colors.accent)
    }
}
