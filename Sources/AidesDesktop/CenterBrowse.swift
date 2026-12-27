import AidesCore
import SwiftUI

/// At the sidebar collapse point the content gets *wider*. Use the window
/// breakpoint as well as the space left for text after buttons and icons.
struct CenterBrowseLayout {
    let width: CGFloat
    let windowWidth: CGFloat
    let uiSize: CGFloat

    var small: Bool { windowWidth <= 830 }
    var gap: CGFloat { small ? 22 : min(42, windowWidth * 0.038) }
    var single: Bool { windowWidth <= 705 || width < 2 * (228 + max(0, uiSize - 13) * 15) + gap }
    var topicColumns: Int { single || width < 28 + 3 * (150 + max(0, uiSize - 13) * 16) ? 1 : 3 }

    func columns(for page: CenterPage) -> Int {
        if case .topic = page { return 1 }
        if single { return 1 }
        if page != .discover, windowWidth >= 1130,
           width >= 3 * (245 + max(0, uiSize - 13) * 16) + gap * 2 { return 3 }
        return 2
    }
}

private func componentCount(_ count: Int) -> String {
    ccText(count == 1 ? "1 component" : "\(count) components", "\(count) 个组件")
}

private struct BrowseLink<Label: View>: View {
    @Environment(CenterModel.self) private var model
    @FocusState private var focused: Bool
    let id: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    private func activate() {
        model.focus = id
        action()
    }

    var body: some View {
        Button(action: activate, label: label)
            .focused($focused)
            .onKeyPress(.return) { activate(); return .handled }
            .onChange(of: model.navigationID, initial: true) {
                if model.focus == id { focused = true }
            }
            .accessibilityIdentifier(id)
    }
}

struct CenterBrowse: View {
    @Environment(CenterModel.self) private var model
    @Environment(\.desktopTypography) private var typography
    let width: CGFloat
    let windowWidth: CGFloat

    private var layout: CenterBrowseLayout {
        .init(width: width, windowWidth: windowWidth, uiSize: typography.uiSize)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if model.failure != nil || model.readOnly || model.catalog == nil {
                catalogNotice
            }
            if let catalog = model.catalog, !catalog.items("entries").isEmpty {
                if model.page == .discover { discover(model.entries) }
                else { results(model.results) }
            } else if model.catalog != nil, model.failure == nil, !model.readOnly {
                empty(catalog: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func discover(_ items: [CenterItem]) -> some View {
        if let feature = model.feature, let item = items.first(where: { $0.shortID == feature.fieldID }) {
            CenterFeature(item: item, feature: feature, layout: layout)
        }
        let daily = model.daily
        if !daily.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    heading(ccText("Everyday tools", "日常工具"))
                    Spacer(minLength: 0)
                    BrowseLink(id: "center-see-all", action: { model.navigate(.all) }) {
                        HStack(spacing: 4) {
                            Text(ccText("See all", "查看全部")).desktopUIFont(.callout)
                            Image(systemName: "chevron.right").desktopUIFont(.caption2)
                        }.frame(minHeight: 24)
                    }
                    .desktopLink()
                }
                grid(daily)
            }
        }
        let topics = model.topics
        if !topics.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                heading(ccText("Explore by task", "按场景探索"))
                let columns = layout.topicColumns
                let gap: CGFloat = columns == 1 ? 9 : 14
                let tracks = Array(repeating: GridItem(.flexible(), spacing: gap), count: columns)
                LazyVGrid(columns: tracks, spacing: gap) {
                    ForEach(topics, id: \.fieldID) { topic in
                        let art = items.first { $0.shortID == topic.text("imageID") }
                        CenterTopicCard(topic: topic, art: art, layout: layout)
                    }
                }
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: typography.uiSize + 4, weight: .semibold))
            .frame(minHeight: 25)
            .accessibilityAddTraits(.isHeader)
    }

    private func countLabel(_ count: Int) -> String {
        let amount = componentCount(count)
        switch model.page {
        case .search: return ccText("Found \(amount)", "找到 \(amount)")
        case .topic: return ccText("Choose from \(amount)", "按需选择，共 \(amount)")
        default: return amount
        }
    }

    @ViewBuilder private func results(_ items: [CenterItem]) -> some View {
        if items.isEmpty {
            empty(catalog: false)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Text(countLabel(items.count))
                    .desktopUIFont(.body, monospacedDigit: true)
                    .foregroundStyle(DesktopSecondary())
                    .frame(minHeight: 22)
                grid(items)
            }
        }
    }

    private func grid(_ items: [CenterItem]) -> some View {
        let columns = layout.columns(for: model.page)
        let cellWidth = (width - CGFloat(columns - 1) * layout.gap) / CGFloat(columns)
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: layout.gap), count: columns), spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                CenterRow(item: item, width: cellWidth, first: index < columns, small: layout.small)
                    .id(item.id)
            }
        }
    }

    private var catalogTitle: String {
        guard let catalog = model.catalog else { return ccText("Catalog unavailable", "无法获取官方目录") }
        if !model.connected { return ccText("Reconnect to the workspace to install components.", "重新连接工作区后才能安装组件。") }
        if catalog.flag("cached") { return ccText("Offline catalog is read-only", "离线目录仅供浏览") }
        return ccText("Update the App Server to install components.", "更新工作区服务器后可安装组件。")
    }

    private var catalogNotice: some View {
        let cached = model.catalog?.flag("cached") == true
        return VStack(alignment: .leading, spacing: 7) {
            Label(catalogTitle, systemImage: cached ? "wifi.slash" : "exclamationmark.triangle")
                .desktopUIFont(.headline)
                .foregroundStyle(DesktopWarning())
            if let failure = model.failure {
                Text(verbatim: failure)
            } else if let reason = model.catalog?.text("reason"), !reason.isEmpty {
                Text(verbatim: L10n.error(reason))
            }
            if cached {
                let checked = model.catalog?.text("checkedAt") ?? ""
                let date = try? Date(checked, strategy: .iso8601)
                Text(date.map { ccText("Last verified ", "上次核验时间 ") + $0.formatted(date: .abbreviated, time: .shortened) }
                     ?? ccText("Last verification time unknown", "上次核验时间未知"))
                .foregroundStyle(DesktopSecondary())
            }
            SettingsActions {
                if model.connected { retry }
                BrowseLink(id: "center-view-installed", action: { model.navigate(.installed) }) {
                    Text(ccText("View installed", "查看已安装"))
                }.desktopLink()
            }
        }
        .desktopUIFont(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var retry: some View {
        Button(ccText("Reload", "重新加载")) { Task { await model.load(force: true) } }
            .buttonStyle(.desktopFlat)
            .disabled(!model.connected || model.loading || model.checking || model.client.busy)
    }

    private func empty(catalog: Bool) -> some View {
        VStack(spacing: 11) {
            Image(systemName: catalog ? "shippingbox" : "magnifyingglass")
                .desktopUIFont(.largeTitle).foregroundStyle(DesktopSecondary())
            heading(catalog ? ccText("No published components yet", "暂无已发布的组件")
                            : ccText("No matching components", "没有找到匹配的组件"))
            if catalog { retry }
            else if case .search = model.page {
                Button(ccText("Clear search", "清除搜索")) { model.search("") }
                    .buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("center-clear-empty-search")
            } else {
                BrowseLink(id: "center-browse-all", action: { model.navigate(.all) }) {
                    Text(ccText("Browse all components", "浏览全部组件"))
                }.desktopLink().desktopUIFont(.body)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 70)
    }
}

private struct CenterFeature: View {
    @Environment(CenterModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.desktopPalette) private var palette
    @ViewState private var hovering = false
    let item: CenterItem
    let feature: ComponentJSON
    let layout: CenterBrowseLayout

    // The banner is printed on warm paper in both appearances.
    private let paper = Color(red: 252/255, green: 245/255, blue: 233/255)
    private var inset: CGFloat { layout.small ? 17 : min(38, layout.windowWidth * 0.03) }
    private var detached: Bool { layout.width < layout.uiSize * 29 }
    private var titleSize: CGFloat {
        let size = layout.windowWidth <= 705 ? 20 : min(32, max(21, layout.windowWidth * 0.0265))
        return size + layout.uiSize - 13
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if detached {
                Color.clear.frame(height: max(90, layout.width * 2 / 7))
                    .background { banner }
            }
            copy
                .padding(.horizontal, inset)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity, minHeight: detached ? 0 : min(226, max(168, layout.windowWidth * 0.192)),
                       alignment: .leading)
                .background {
                    if !detached { banner }
                }
        }
        .background(paper)
        .clipShape(.rect(cornerRadius: 17))
        .contentShape(.rect(cornerRadius: 17))
        .onHover { hovering = $0 }
    }

    private var banner: some View {
        GeometryReader { proxy in
            CenterArt(entry: item.entry, kind: "banner", size: 0, fallback: item.symbol)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(hovering && !reduceMotion ? 1.018 : 1, anchor: .init(x: 0.78, y: 0.60))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: hovering)
            if !detached, layout.small || layout.uiSize > 14 || solid || palette.increased {
                let edge: CGFloat = solid || palette.increased ? 0.60 : 0.37
                LinearGradient(stops: [.init(color: paper, location: 0),
                                       .init(color: paper.opacity(solid ? 1 : 0.94), location: edge),
                                       .init(color: paper.opacity(solid ? 1 : 0.78), location: max(edge, 0.54)),
                                       .init(color: .clear, location: solid ? edge : 0.85)],
                               startPoint: .leading, endPoint: .trailing)
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }

    private var copy: some View {
        let width = max(1, layout.width - 2 * inset)
        let ink = Color(red: 37/255, green: 39/255, blue: 37/255)
        return VStack(alignment: .leading, spacing: 0) {
            BrowseLink(id: "center-feature", action: { model.open(item) }) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 7) {
                        CenterArt(entry: item.entry, kind: "mono", size: 19, fallback: item.symbol)
                            .accessibilityHidden(true)
                        Text(verbatim: item.name)
                            .desktopUIFont(.callout, weight: .semibold)
                    }
                    Text(verbatim: feature.text("title"))
                        .font(.system(size: titleSize, weight: .semibold))
                        .tracking(-titleSize * 0.025)
                        .frame(minHeight: titleSize * 1.3)
                        .padding(.top, 10)
                    Text(verbatim: feature.text("subtitle"))
                        .desktopUIFont(layout.windowWidth <= 570 ? .callout : .body)
                        .foregroundStyle(palette.increased ? ink : Color(red: 71/255, green: 73/255, blue: 64/255))
                        .frame(minHeight: 20)
                        .padding(.top, 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint(ccText("View component details", "查看组件详情"))
            BrowseLink(id: "center-feature-action", action: { model.action(item) }) {
                Text(verbatim: item.actionTitle).desktopUIFont(.callout, weight: .semibold)
            }
            .buttonStyle(.desktopFlatProminent)
            .disabled(item.actionable && (model.loading || model.checking || model.client.busy ||
                      ((item.installation == nil || item.needsUpdate) && model.readOnly)))
            .accessibilityLabel(item.actionTitle + " " + item.name)
            .padding(.top, 16)
        }
        .frame(maxWidth: width * (detached ? 1 : layout.small ? 0.56 : 0.48), alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(ink)
        .multilineTextAlignment(.leading)
    }
}

private struct CenterTopicCard: View {
    @Environment(CenterModel.self) private var model
    @Environment(\.desktopPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovering = false
    let topic: ComponentJSON
    let art: CenterItem?
    let layout: CenterBrowseLayout

    private var wash: DesktopPalette.RGB {
        switch topic.text("tint") {
        case "purple": palette.dark ? .init(51/255, 46/255, 67/255) : .init(240/255, 237/255, 249/255)
        case "sand": palette.dark ? .init(67/255, 54/255, 40/255) : .init(251/255, 240/255, 222/255)
        default: palette.dark ? .init(40/255, 52/255, 65/255) : .init(234/255, 242/255, 250/255)
        }
    }

    var body: some View {
        let stacked = layout.topicColumns == 1
        let size: CGFloat = stacked ? 84 : layout.windowWidth <= 940 ? 74 : 101
        let inset: CGFloat = layout.small ? 13 : 16
        BrowseLink(id: "center-topic-\(topic.fieldID)", action: { model.navigate(.topic(topic.fieldID)) }) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: topic.text("title"))
                    .font(.system(size: layout.uiSize + 1, weight: .semibold))
                Text(componentCount(topic.strings("members").count))
                    .desktopUIFont(.callout, monospacedDigit: true)
                    .foregroundStyle(palette.readable(wash.mix(palette.text, 0.70), on: wash,
                                                       target: palette.increased ? 7 : 4.8, minimumMix: 0).color)
            }
            .foregroundStyle(palette.text.color)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(inset)
            .padding(.trailing, size - inset)
            .frame(maxWidth: .infinity, minHeight: stacked ? 72 : 108, alignment: .topLeading)
            .background(wash.color)
            .overlay(alignment: .bottomTrailing) {
                if let art {
                    CenterArt(entry: art.entry, kind: "illustration", size: size, fallback: art.symbol)
                        .offset(x: -4, y: hovering && !reduceMotion ? 1 : 4)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: hovering)
                        .accessibilityHidden(true)
                }
            }
            .clipShape(.rect(cornerRadius: 14))
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
