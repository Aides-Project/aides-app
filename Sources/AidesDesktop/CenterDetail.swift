import AidesCore
import SwiftUI

/// A catalog offer can differ from the installed generation. A missing
/// installed version must never fall back to the offer in this header.
struct CenterHeader {
    let item: CenterItem

    var versionLabels: [String] {
        let offered = item.entry?.text("version") ?? ""
        guard let installation = item.installation else { return offered.isEmpty ? [] : [offered] }
        let current = installation["manifest"]?.text("version") ?? ""
        let label = current.isEmpty ? L10n.text("Installed version unknown")
            : L10n.text("Installed ") + current
        guard !offered.isEmpty, current != offered else { return [label] }
        return [label, L10n.text("Catalog ") + offered]
    }

    var action: String? {
        item.installation != nil ? item.managementTitle : (item.actionable ? item.actionTitle : nil)
    }
}

/// The outer sheet owns navigation, scroll position and review presentation.
struct CenterDetail: View {
    let item: CenterItem
    let width: CGFloat
    @Environment(CenterModel.self) private var model
    @Environment(CenterMedia.self) private var media
    @Environment(\.desktopTypography) private var type
    @Environment(\.desktopPalette) private var palette
    @ViewState private var bannerReserved: Bool?
    @ViewState private var loaded: (Request, ComponentJSON?)?
    @FocusState private var focused: String?

    private var actionFocus: String { "detail-action-" + item.id }
    private func tabFocus(_ value: CenterTab) -> String { "detail-tab-\(value)-" + item.id }

    private struct Request: Equatable {
        let id, locale, workspace, digest, detailHash: String
        let epoch, retryID: UUID
    }

    private var request: Request {
        Request(id: item.id, locale: model.locale, workspace: model.client.catalog?.text("workspaceID") ?? "",
                digest: item.entry?.text("digest") ?? "", detailHash: item.copy?["detail"]?.text("sha256") ?? "",
                epoch: model.client.epoch, retryID: media.retryID)
    }

    private var selected: CenterTab {
        model.tab == .manage && item.installation == nil ? .overview : model.tab
    }

    var body: some View {
        // Freeze placement even if the first descriptor itself arrives late.
        let reserve = bannerReserved ?? media.hasArt(for: model.artworkEntry(for: item), kind: "banner")
        let key = request
        let detail = loaded?.0 == key ? loaded?.1 : nil
        VStack(alignment: .leading, spacing: 20) {
            header.padding(.top, 12)
            tabs
            switch selected {
            case .overview:
                CenterDetailOverview(item: item, width: width, detail: detail, reserve: reserve)
            case .permissions:
                CenterDetailPermissions(item: item, width: width)
            case .history:
                if item.copy != nil && loaded?.0 != key {
                    ProgressView(L10n.text("Loading changelog…")).controlSize(.small)
                } else {
                    CenterDetailHistory(item: item, detail: detail)
                }
            case .manage:
                CenterManage(item: item, width: width)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { if bannerReserved == nil { bannerReserved = reserve } }
        .onChange(of: model.navigationID, initial: true) {
            if let target = model.focus, target == actionFocus || target == tabFocus(selected) {
                focused = target
            }
        }
        .onChange(of: focused) {
            if let focused { model.focus = focused }
        }
        .task(id: key) {
            guard let entry = item.entry, item.copy != nil else { loaded = (key, nil); return }
            let response = await media.detail(for: entry)
            guard !Task.isCancelled, key == request else { return }
            loaded = (key, response)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            let metadata = CenterHeader(item: item)
            let stacked = width < (item.needsUpdate ? 32 : 25) * type.uiSize + 84
            HStack(spacing: 16) {
                CenterArt(entry: model.artworkEntry(for: item), kind: "color", size: 68, fallback: item.symbol)
                    .frame(width: 68, height: 68).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: item.name).font(.system(size: type.pointSize(for: .title2) + 2, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    SettingsActions {
                        if !item.category.isEmpty { Text(verbatim: item.category) }
                        ForEach(metadata.versionLabels, id: \.self) { label in
                            Text(verbatim: label)
                        }
                    }
                    .desktopUIFont(.callout, monospacedDigit: true).foregroundStyle(DesktopSecondary())
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if !stacked { actions(metadata).fixedSize() }
            }
            if stacked { SettingsActions { actions(metadata) } }
            if !item.actionable, item.installation == nil {
                SettingsActions {
                    Text(verbatim: blockedReason).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        .fixedSize(horizontal: false, vertical: true)
                    if model.connected && item.status != "incompatible" {
                        Button(L10n.text("Reload", id: "centerDetail.reload")) { Task { await model.load(force: true) } }
                            .buttonStyle(.desktopFlat)
                            .disabled(model.loading || model.checking || model.client.busy)
                    }
                }
            }
        }
    }

    private var blockedReason: String {
        if !model.connected {
            return L10n.text("Reconnect to the workspace to install components.")
        }
        if item.status == "offline" {
            return L10n.text("The cached catalog is read-only. Reconnect and reload to install.")
        }
        if item.status == "incompatible" {
            return L10n.text("Update the App Server to install this version.")
        }
        return L10n.text("This version is unavailable. Reload to check the signed catalog.")
    }

    private func performAction() {
        model.focus = actionFocus
        if item.installation == nil { model.review(item) }
        else { model.tab = .manage }
    }

    @ViewBuilder private func actions(_ metadata: CenterHeader) -> some View {
        if selected != .manage, let title = metadata.action {
            if item.needsUpdate {
                Button(item.actionTitle) { model.review(item) }
                    .buttonStyle(.desktopFlat)
                    .disabled(model.readOnly || model.loading || model.checking || model.client.busy)
                    .accessibilityIdentifier("component-detail-update")
            }
            Button(action: performAction) {
                Text(verbatim: title).desktopUIFont(.body, weight: .semibold)
                    .padding(.horizontal, 2).frame(minHeight: 32)
            }
            .buttonStyle(.desktopFlatProminent)
            .focused($focused, equals: actionFocus)
            .onKeyPress(.return) { performAction(); return .handled }
            .disabled(model.loading || model.checking || model.client.busy ||
                      (item.installation == nil && model.readOnly))
            .accessibilityIdentifier("component-detail-action")
        }
    }

    private var tabs: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 22) { firstTabs; lastTabs }.fixedSize()
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 16) { firstTabs }
                HStack(spacing: 16) { lastTabs }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .bottom) { Divider() }
    }

    @ViewBuilder private var firstTabs: some View {
        tab(.overview, L10n.text("Overview"))
        tab(.permissions, L10n.text("Permissions & Data"))
    }

    @ViewBuilder private var lastTabs: some View {
        tab(.history, L10n.text("Changelog"))
        if item.installation != nil { tab(.manage, L10n.text("Manage")) }
    }

    private func tab(_ value: CenterTab, _ label: String) -> some View {
        let current = selected == value
        func select() {
            model.tab = value
            model.focus = tabFocus(value)
        }
        return Button(action: select) {
            Text(verbatim: label).desktopUIFont(.body, weight: current ? .semibold : .regular)
                .foregroundStyle(current ? palette.text.color : palette.secondary.color)
                .padding(.top, 10).padding(.bottom, 14)
                .overlay(alignment: .bottom) {
                    if current { Rectangle().fill(palette.focus).frame(height: 2) }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focused($focused, equals: tabFocus(value))
        .onKeyPress(.return) { select(); return .handled }
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityIdentifier("component-detail-tab-\(value)")
    }
}

struct CenterDetailFact: View {
    let label, value: String
    let width: CGFloat
    @Environment(\.desktopTypography) private var type

    var body: some View {
        let stacked = width < type.uiSize * 23
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
                             : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 17))
        layout {
            Text(verbatim: label).foregroundStyle(DesktopSecondary())
                .frame(width: stacked ? nil : width * 0.24, alignment: .leading)
            Text(verbatim: value).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .desktopUIFont(.body)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }
}
