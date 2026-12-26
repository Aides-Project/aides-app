import SwiftUI

struct CenterSidebar: View {
    let width: CGFloat
    let focusToken: Int
    let closeOverlay: () -> Void
    let escape: () -> Void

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
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) {
                    Image(systemName: "square.stack.3d.up").desktopUIFont(.title2).accessibilityHidden(true)
                    Text(ccText("Components", "组件"))
                        .font(.system(size: typography.uiSize + 5, weight: .semibold))
                }
                Text(ccText("Components", "组件")).desktopUIFont(.headline)
            }
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 10)
            .frame(minHeight: 59)
            CenterSearch(width: width, focusToken: focusToken, submit: closeOverlay, escape: escape)
                .padding(.horizontal, 3)
                .padding(.bottom, 14)

            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        row(.discover, "safari", ccText("Discover", "发现"))
                        row(.all, "square.grid.2x2", ccText("All Components", "全部组件"))
                        heading(ccText("Workspace", "工作区"))
                        row(.installed, "shippingbox", ccText("Installed", "已安装"), count: model.client.installations.count)
                        row(.updates, "arrow.up.circle", ccText("Available Updates", "可用更新"), count: model.updates.count)
                        if !model.categories.isEmpty {
                            heading(ccText("Categories", "分类"))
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
            Divider().padding(.horizontal, 8)
            host.padding(.top, 8).padding(.bottom, 15)
        }
        .padding(.horizontal, width >= 212 ? 14 : 9)
    }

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
            .foregroundStyle(palette.increased ? .primary : .secondary)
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
                .desktopUIFont(tight ? .sidebar : .body, weight: active ? .semibold : .regular)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if count > 0 {
                Text(count.formatted())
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
            Image(systemName: "desktopcomputer").desktopUIFont(.title3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.hostName).desktopUIFont(tight ? .sidebar : .body, weight: .semibold).lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(model.connected ? palette.addition : palette.warning)
                        .frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(model.connected ? ccText("Connected", "工作区已连接") : ccText("Disconnected", "工作区未连接"))
                        .desktopUIFont(.caption)
                        .foregroundStyle(palette.increased ? .primary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !tight {
                Image(systemName: "chevron.right").desktopUIFont(.caption2).accessibilityHidden(true)
            }
        }
        .help(ccText("Workspace and Sources", "工作区与数据来源"))
        .accessibilityHint(ccText("Workspace and Sources", "工作区与数据来源"))
        .accessibilityIdentifier("component-center-host")
    }
}

private struct CenterNavigationButton<Label: View>: View {
    let tight: Bool
    let active: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @Environment(\.desktopPalette) private var palette
    @ViewState private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            HStack(spacing: tight ? 5 : 10, content: label)
                .padding(.horizontal, tight ? 5 : 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .foregroundStyle(palette.text.color)
                .background(active ? palette.selection.background : hovered ? palette.hover.background : .clear, in: shape)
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
