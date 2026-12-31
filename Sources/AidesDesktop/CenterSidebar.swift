import SwiftUI

struct CenterSidebar: View {
    let width: CGFloat
    let focusToken: Int
    let closeOverlay: () -> Void
    let escape: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(CenterModel.self) private var model
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography

    private var tight: Bool { width < typography.uiSize * 12 }

    private var selected: CenterPage {
        if case .topic = model.page { return .discover }
        return model.page
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ManagementSidebarHeader(title: L10n.text("Components"), identifier: "component-center",
                                    back: { dismiss() }) {
                CenterSearch(width: width, focusToken: focusToken, submit: closeOverlay, escape: escape)
            }
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        row(.discover, "safari", L10n.text("Discover"))
                        row(.all, "square.grid.2x2", L10n.text("All Components"))
                        heading(L10n.text("Workspace"))
                        row(.installed, "shippingbox", L10n.text("Installed"), count: model.connected ? model.client.installations.count : 0)
                        row(.updates, "arrow.up.circle", L10n.text("Available Updates"), count: model.connected ? model.updates.count : 0)
                        if model.connected && !model.categories.isEmpty {
                            heading(L10n.text("Categories"))
                            ForEach(model.categories, id: \.self) { category in
                                row(.category(category), categoryIcon(category), ccCategory(category))
                            }
                        }
                    }
                    .padding(.vertical, 1)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: selected, initial: true) { _, page in reader.scrollTo(page) }
                .onChange(of: model.categories) { reader.scrollTo(selected) }
            }
            .padding(.horizontal, inset)
            Divider().overlay(palette.edge.color).padding(.horizontal, inset + 8)
            host.padding(.horizontal, inset).padding(.top, 8).padding(.bottom, 15)
        }
    }

    private var inset: CGFloat { width >= 212 ? 14 : 9 }

    private func categoryIcon(_ category: String) -> String {
        switch category {
        case "productivity": "briefcase"
        case "knowledge": "book"
        case "developer": "chevron.left.forwardslash.chevron.right"
        case "finance": "wallet.bifold"
        default: "square.grid.2x2"
        }
    }

    private func heading(_ name: String) -> some View {
        Text(name)
            .desktopUIFont(.sidebarGroup, weight: .semibold)
            .foregroundStyle(palette.secondary.color)
            .padding(.horizontal, 10)
            .padding(.top, 19)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ page: CenterPage, _ symbol: String, _ title: String, count: Int = 0) -> some View {
        let active = selected == page
        let badge = page == .updates
        return CenterNavigationButton(tight: tight, active: active) {
            model.navigate(page)
            closeOverlay()
        } label: {
            Image(systemName: symbol)
                .desktopUIFont(.title3)
                .frame(width: typography.uiSize + 4)
                .foregroundStyle(active ? palette.link : palette.text.color)
                .accessibilityHidden(true)
            Text(title)
                .desktopUIFont(.sidebar, weight: active ? .medium : .regular)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if count > 0 {
                Text(count.formatted(.number.locale(L10n.locale)))
                    .desktopUIFont(.caption, weight: badge ? .semibold : .regular, monospacedDigit: true)
                    .foregroundStyle(badge ? palette.link : palette.text.color)
                    .padding(.horizontal, badge ? 4 : 0)
                    .frame(minWidth: badge ? 19 : nil, minHeight: 18)
                    .background(badge && !active ? palette.selection.background : .clear,
                                in: RoundedRectangle(cornerRadius: 7))
                    .fixedSize()
            }
        }
        .accessibilityIdentifier("center-nav-" + navigationKey(page))
        .id(page)
    }

    private func navigationKey(_ page: CenterPage) -> String {
        switch page {
        case .category(let name): name
        case .discover: "discover"
        case .all: "all"
        case .installed: "installed"
        case .updates: "updates"
        case .search, .topic, .sources: "other"
        }
    }

    private var host: some View {
        CenterNavigationButton(tight: tight, active: selected == .sources) {
            model.navigate(.sources)
            closeOverlay()
        } label: {
            Image(systemName: model.workspace.serverDeviceSymbol).desktopUIFont(.title3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: model.hostName).desktopUIFont(.sidebar, weight: .semibold)
                    .lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: model.connectionStatus)
                    .desktopUIFont(.caption)
                    .foregroundStyle(model.connected || model.workspace.isConnectionBusy ? palette.secondary.color : palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !tight {
                Image(systemName: "chevron.forward").desktopUIFont(.caption2).accessibilityHidden(true)
            }
        }
        .help(L10n.text("Workspace and Sources") + "\n" + model.hostName)
        .accessibilityHint(L10n.text("Workspace and Sources"))
        .accessibilityIdentifier("component-center-host")
    }
}

struct CenterNavigationButton<Label: View>: View {
    let tight: Bool
    let active: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @Environment(\.desktopPalette) private var palette
    @Environment(\.appearsActive) private var windowActive
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            HStack(spacing: tight ? 5 : 10, content: label)
                .padding(.horizontal, tight ? 5 : 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .foregroundStyle(active ? palette.selection.foreground : palette.text.color)
                .background(active ? palette.selection.background :
                            enabled && windowActive && hovered ? palette.hover.background : .clear, in: shape)
                .overlay {
                    if active && palette.increased { shape.strokeBorder(palette.focus) }
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(true, interactions: .activate)
        .onKeyPress(.return) { action(); return .handled }
        .onHover { hovered = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
