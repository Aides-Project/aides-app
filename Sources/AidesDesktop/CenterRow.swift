import SwiftUI

/// Opening a component and taking the next step are separate, keyboard-accessible
/// actions. Workspace pages may replace only the subtitle and the next step.
struct CenterRow: View {
    let item: CenterItem
    let width: CGFloat
    let first: Bool
    var subtitle: String? = nil
    var compact = false
    var small = false
    var actionLabel: String? = nil
    var action: (() -> Void)? = nil
    var expansion: Binding<Bool>? = nil

    @Environment(CenterModel.self) private var model
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @ViewState private var hovering = false
    @FocusState private var focus: Control?
    private enum Control { case details, expansion, action }

    private var iconSize: CGFloat { small ? 38 : 44 }
    private var gap: CGFloat { small ? 9 : 12 }
    private var label: String { actionLabel ?? item.actionTitle }
    private var detail: String { subtitle ?? item.summary }
    private var canAct: Bool {
        if action == nil && (!item.actionable || (item.installation != nil && !item.needsUpdate)) { return true }
        return item.actionable && !model.readOnly && !model.loading && !model.checking
    }
    private var stacked: Bool {
        width < (expansion == nil ? 205 : 260) + max(0, typography.uiSize - 13) * 13
    }

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                             : AnyLayout(HStackLayout(spacing: gap))
        layout {
            details
            controls.padding(.leading, stacked ? iconSize + gap : 0)
        }
        .padding(.vertical, compact ? 0 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background {
            if hovering || focus != nil {
                RoundedRectangle(cornerRadius: 12)
                    .fill(palette.hover.background)
                    .padding(.horizontal, -8)
                    .padding(.vertical, compact ? -6 : 2)
            }
        }
        .overlay(alignment: .top) {
            if !first {
                Rectangle().fill(palette.surface.mix(palette.text, palette.increased ? 0.40 : 0.105).color)
                    .frame(height: 1).padding(.leading, iconSize + gap).allowsHitTesting(false)
            }
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onChange(of: model.navigationID, initial: true) {
            if model.focus == "open-" + item.id { focus = .details }
            if model.focus == "action-" + item.id && canAct { focus = .action }
        }
    }

    private func open() {
        model.focus = "open-" + item.id
        model.open(item)
    }

    private var subtitleInk: Color {
        let surface = hovering || focus != nil ? palette.hover.fill : palette.surface
        return palette.readable(surface.mix(palette.text, 0.65), on: surface,
                                target: palette.increased ? 7 : 4.8, minimumMix: 0).color
    }

    private var details: some View {
        Button(action: open) {
            HStack(spacing: gap) {
                CenterArt(entry: model.artworkEntry(for: item), kind: "color", size: iconSize, fallback: item.symbol)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.name)
                        .font(.system(size: typography.uiSize + 1, weight: .semibold))
                    if !detail.isEmpty {
                        Text(verbatim: detail)
                            .desktopUIFont(.callout)
                            .lineSpacing(2)
                            .foregroundStyle(subtitleInk)
                            .lineLimit(subtitle == nil ? 2 : nil)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 41, alignment: .leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focused($focus, equals: .details)
        .onKeyPress(.return) { open(); return .handled }
        .help(item.name + "\n" + detail)
        .accessibilityLabel(item.name)
        .accessibilityValue(detail)
        .accessibilityIdentifier("center-open-\(item.shortID)")
    }

    private func perform() {
        guard canAct else { return }
        model.focus = "action-" + item.id
        if let action { action() }
        else if item.actionable { model.action(item) }
        else { model.open(item) }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if let expansion {
                Button { expansion.wrappedValue.toggle() } label: {
                    Image(systemName: expansion.wrappedValue ? "chevron.down" : "chevron.right")
                        .desktopUIFont(.caption, weight: .semibold)
                        .frame(width: 26, height: 26).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .focused($focus, equals: .expansion)
                .onKeyPress(.return) { expansion.wrappedValue.toggle(); return .handled }
                .accessibilityLabel(ccText("Area access", "领域状态") + " · " + item.name)
                .accessibilityValue(expansion.wrappedValue ? ccText("Expanded", "已展开") : ccText("Collapsed", "已收起"))
            }
            Button(action: perform) { Text(label).desktopUIFont(.callout, weight: .semibold) }
                .buttonStyle(CenterRowButton(small: small, emphasized: item.actionable && (item.installation == nil || item.needsUpdate)))
                .focused($focus, equals: .action)
                .disabled(!canAct)
                .onKeyPress(.return) { perform(); return .handled }
                .accessibilityLabel(label + " " + item.name)
                .accessibilityIdentifier("center-action-\(item.shortID)")
        }
        .fixedSize()
    }
}

private struct CenterRowButton: ButtonStyle {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovering = false
    let small: Bool
    let emphasized: Bool

    func makeBody(configuration: Configuration) -> some View {
        let active = enabled && (hovering || configuration.isPressed)
        let pair = palette.action(hovered: hovering, pressed: configuration.isPressed, enabled: enabled, prominent: emphasized)
        // Keep the resting pill a lighter tint than the primary detail action.
        let resting = emphasized ? palette.hover.fill : palette.surface.mix(palette.text, 0.055)
        let fill = active || !enabled ? pair.fill : resting
        let ink = active || !enabled ? pair.ink : palette.readable(
            emphasized ? palette.accent : fill.mix(palette.text, 0.69), on: fill,
            target: palette.increased ? 7 : 4.8, minimumMix: 0.05)
        configuration.label
            .foregroundStyle(ink.color)
            .padding(.horizontal, small ? 8 : 11)
            .padding(.vertical, small ? 5 : 6)
            .frame(minWidth: small ? 48 : 55, minHeight: small ? 25 : 27)
            .background(fill.color, in: Capsule())
            .overlay { if palette.increased { Capsule().strokeBorder(ink.color).allowsHitTesting(false) } }
            .contentShape(Capsule())
            .onHover { hovering = $0 }
    }
}
