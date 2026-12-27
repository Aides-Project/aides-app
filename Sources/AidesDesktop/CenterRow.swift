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
    var installedList = false

    @Environment(CenterModel.self) private var model
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Environment(\.appearsActive) private var windowActive
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovering = false
    @FocusState private var focus: Control?
    private enum Control { case details, expansion, action, uninstall }

    private var iconSize: CGFloat { small ? 38 : 44 }
    private var gap: CGFloat { small ? 9 : 12 }
    private var label: String { installedList ? item.managementTitle : actionLabel ?? item.actionTitle }
    private var detail: String { subtitle ?? item.summary }
    private var canAct: Bool {
        if installedList { return item.installation != nil }
        if action == nil && (!item.actionable || (item.installation != nil && !item.needsUpdate)) { return true }
        return item.actionable && !model.readOnly && !model.loading && !model.checking && !model.client.busy
    }
    private var stacked: Bool {
        let minimum: CGFloat = installedList ? 29 : (label.count > 10 ? 23 : 18)
        return width < iconSize + gap + minimum * typography.uiSize
    }

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                             : AnyLayout(HStackLayout(spacing: gap))
        layout {
            details
            controls
                .fixedSize(horizontal: !stacked, vertical: true)
                .padding(.leading, stacked && width > iconSize + gap + 13 * typography.uiSize ? iconSize + gap : 0)
        }
        .padding(.vertical, compact ? 0 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background {
            if enabled && windowActive && (hovering || focus != nil) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(palette.hover.background)
                    .padding(.horizontal, -8)
                    .padding(.vertical, compact ? -6 : 2)
            }
        }
        .overlay(alignment: .top) {
            if !first {
                Rectangle().fill(palette.edge.color)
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
                            .foregroundStyle(palette.secondary.color)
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
        if installedList { model.open(item, tab: .manage) }
        else if let action { action() }
        else if item.actionable { model.action(item) }
        else { model.open(item) }
    }

    private var controls: some View {
        SettingsActions {
            if let expansion {
                Button { expansion.wrappedValue.toggle() } label: {
                    Image(systemName: expansion.wrappedValue ? "chevron.down" : "chevron.right")
                        .desktopUIFont(.caption, weight: .semibold)
                        .frame(width: 26, height: 26).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .focused($focus, equals: .expansion)
                .onKeyPress(.return) { expansion.wrappedValue.toggle(); return .handled }
                .accessibilityLabel(ccText("Area access for ", "领域状态  ") + item.name)
                .accessibilityValue(expansion.wrappedValue ? ccText("Expanded", "已展开") : ccText("Collapsed", "已收起"))
            }
            Button(action: perform) {
                Text(verbatim: label).desktopUIFont(.callout, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(DesktopButtonStyle(prominent: !installedList && item.actionable && (item.installation == nil || item.needsUpdate)))
            .controlSize(small || installedList ? .small : .regular)
            .focused($focus, equals: .action)
            .disabled(!canAct)
            .onKeyPress(.return) { perform(); return .handled }
            .accessibilityLabel(label + " " + item.name)
            .accessibilityIdentifier("center-action-\(item.shortID)")
            if installedList, item.installation != nil {
                CenterUninstallButton(item: item, origin: .installed)
                    .focused($focus, equals: .uninstall)
                    .padding(.leading, stacked ? 0 : 8)
            }
        }
    }
}
