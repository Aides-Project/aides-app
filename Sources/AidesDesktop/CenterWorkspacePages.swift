import AidesCore
import SwiftUI

/// Read-only workspace projections. Neither visiting this page nor expanding a
/// membership starts a scan, installs a version, or enables an Area.
struct CenterWorkspacePages: View {
    let width: CGFloat
    @Environment(CenterModel.self) private var model
    @Environment(\.desktopTypography) private var type
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        Group {
            if model.page == .sources {
                sources
            } else if !model.connected {
                CenterConnectionRecovery()
            } else if model.client.catalog == nil {
                if model.loading { ProgressView() }
                else { empty(ccText("Could not load installed components.", "无法载入已安装的组件。")) }
            } else if model.page == .installed {
                installed
            } else if model.page == .updates {
                updates
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func empty(_ message: String, browse: Bool = false) -> some View {
        VStack(spacing: 14) {
            Image(systemName: browse ? "shippingbox" : "wifi.exclamationmark")
                .desktopUIFont(.largeTitle).foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
            Text(verbatim: message).desktopUIFont(.title3, weight: .semibold).multilineTextAlignment(.center)
            if browse {
                Button(ccText("Browse all components", "浏览全部组件")) { model.navigate(.all) }.desktopLink()
            } else if model.connected { reload }
        }
        .padding(.vertical, 80).frame(maxWidth: .infinity)
    }

    private var reload: some View {
        Button(ccText("Reload", "重新载入")) { Task { await model.load(force: true) } }
            .buttonStyle(.desktopFlatProminent)
            .disabled(!model.connected || model.loading || model.media.loading || model.checking || model.client.busy)
            .accessibilityIdentifier("component-center-reload")
    }

    @ViewBuilder private var installed: some View {
        let items = model.installed
        if items.isEmpty {
            empty(ccText("No components installed", "尚未安装组件"), browse: true)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !model.workspace.isLocalMode {
                    Label(model.hostName, systemImage: model.workspace.serverDeviceSymbol)
                        .desktopUIFont(.body).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 3).padding(.bottom, 12)
                }
                ForEach(items) { item in
                    CenterInstalledRow(item: item, width: width, first: item.id == items.first?.id)
                }
            }
        }
    }

    private var updates: some View {
        let official = model.installed.filter { $0.installation?.acceptsOfficialUpdates == true }
        let pending = model.updates
        let outcomes = official.filter { !$0.needsUpdate && resultText($0) != nil }
        return LazyVStack(alignment: .leading, spacing: 0) {
            banner(official, count: pending.count)
                .padding(.top, 5).padding(.bottom, 16)
            ForEach(pending) { item in
                CenterUpdateRow(item: item, width: width)
            }
            ForEach(outcomes) { item in
                CenterRow(item: item, width: width, first: item.id == outcomes.first?.id,
                          subtitle: resultText(item), small: width <= 600)
            }
            if official.isEmpty {
                Button(ccText("Browse all components", "浏览全部组件")) { model.navigate(.all) }.desktopLink()
            }
        }
    }

    private func resultText(_ item: CenterItem) -> String? {
        if item.status == "repair" { return ccText("Needs repair", "需要修复") }
        if !model.readOnly {
            if item.status == "incompatible" { return ccText("Incompatible", "不兼容") }
            if item.status == "blocked" { return ccText("Update blocked", "更新已阻止") }
            if item.entry == nil { return ccText("No matching catalog entry", "当前目录无匹配条目") }
        }
        guard let row = item.update, row.text("status") != "current" else { return nil }
        if ["available", "review"].contains(row.text("status")) {
            return ccText("Previous result", "上次检查结果") + "\n" + row.updateDescription
        }
        return row.updateDescription
    }

    private func banner(_ official: [CenterItem], count: Int) -> some View {
        let supported = model.client.catalog?.flag("backgroundUpdates") == true
        let stacked = width < type.uiSize * 31
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                             : AnyLayout(HStackLayout(spacing: 15))
        let status = CenterCheckSummary(installations: official.compactMap(\.installation),
                                        rows: official.compactMap(\.update), pending: count,
                                        supported: supported, checkedAt: model.checkedAt,
                                        failure: model.checkFailure, checking: model.checking,
                                        verified: !model.readOnly && official.allSatisfy { $0.status == "installed" })
        return layout {
            HStack(spacing: 15) {
                Image(systemName: status.symbol).desktopUIFont(.title2).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: status.title).desktopUIFont(.body, weight: .medium, monospacedDigit: true)
                        .accessibilityAddTraits(.isHeader)
                    if !status.detail.isEmpty {
                        Text(verbatim: status.detail).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                    if let time = status.timeLabel {
                        Text(verbatim: time).desktopUIFont(.callout, monospacedDigit: true)
                            .foregroundStyle(DesktopSecondary())
                    }
                    if supported && official.contains(where: { $0.installation?.componentUpdatePolicy == "auto" }) {
                        ComponentUpdateNotice(hostName: model.hostName)
                    } else if !model.workspace.isLocalMode && !official.isEmpty {
                        Label(model.hostName, systemImage: model.workspace.serverDeviceSymbol)
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if supported && !official.isEmpty {
                Button(status.retry ? ccText("Try again", "重试") : ccText("Check for Updates", "检查更新")) {
                    Task { await model.checkUpdates() }
                }
                .buttonStyle(.desktopFlat).fixedSize()
                .disabled(model.checking || model.loading || model.client.busy || !model.connected)
                .help(ccText("Checks all eligible official components, including manual updates.",
                             "检查所有支持更新的官方组件，包括手动更新的组件。"))
                .accessibilityIdentifier("component-center-check-updates")
            }
        }
        .padding(19).frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.sidebar.color, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.connected {
                CenterSourceSummary(width: width, reload: reload)
            } else {
                CenterConnectionRecovery()
            }
        }
        .padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keep verification of the install source independent of presentation data.
/// A website refresh can fail while matched cached or bundled copy is still visible.
struct CenterSourceStatus {
    let label: String
    var checkedAt: String?
    var warning: String?

    static func catalog(_ catalog: ComponentJSON?, loading: Bool, readOnly: Bool, now: Date) -> Self {
        if loading { return .init(label: ccText("Checking…", "正在核验…")) }
        guard let catalog else {
            return .init(label: ccText("Unavailable", "不可用"),
                         warning: ccText("Check the host’s network and reload before installing or updating.",
                                         "请检查主机网络并重新载入，再安装或更新。"))
        }
        let stamp = catalog.text("checkedAt")
        if let expiry = catalog["expiresAt"],
           ((try? Date(expiry.stringValue ?? "", strategy: .iso8601)) ?? .distantPast) <= now {
            return .init(label: ccText("Verification expired", "核验已过期"), checkedAt: stamp,
                         warning: ccText("Reload to verify the catalog again.", "请重新载入以核验目录。"))
        }
        if catalog.flag("cached") {
            return .init(label: ccText("Read-only cache", "只读缓存"), checkedAt: stamp,
                         warning: ccText("The host couldn’t verify a new catalog. Reload before installing or updating.",
                                         "主机未能核验新目录，请重新载入后再安装或更新。"))
        }
        if readOnly {
            return .init(label: ccText("Read only", "只读"), checkedAt: stamp,
                         warning: ccText("Update the App Server to install components.", "请更新工作区服务器后再安装组件。"))
        }
        return .init(label: ccText("Verified", "已核验"), checkedAt: stamp)
    }

    static func website(supported: Bool, loading: Bool, failed: Bool, cached: Bool,
                        checkedAt: String, matches: Int?, total: Int) -> Self {
        guard supported else { return .init(label: ccText("Not supported by this host", "主机暂不支持")) }
        if loading { return .init(label: ccText("Loading…", "正在载入…")) }
        guard let matches, matches > 0 || total == 0 else {
            return .init(label: ccText("Using catalog descriptions", "使用目录介绍"),
                         warning: ccText("Website content unavailable. Try reloading later.", "官网资料不可用，请稍后重新载入。"))
        }
        let bundled = checkedAt.isEmpty && cached
        let fallback = bundled ? ccText("Built-in copy", "内置资料") : ccText("Cached", "已缓存")
        var result = Self(label: cached || failed ? fallback : ccText("Loaded", "已载入"),
                          checkedAt: bundled ? nil : checkedAt)
        if failed {
            result.warning = ccText("Refresh failed. Try reloading later.", "刷新失败，请稍后重新载入。")
        } else if matches < total {
            result.warning = ccText("Some components use catalog descriptions.", "部分组件使用目录介绍。")
        }
        return result
    }

    static func installations(_ catalog: ComponentJSON?, loading: Bool) -> Self {
        guard let count = catalog?["installations"]?.arrayValue?.count else {
            if loading { return .init(label: ccText("Loading…", "正在载入…")) }
            return .init(label: ccText("Unknown", "未核实"),
                         warning: ccText("Reload to check installed components.", "请重新载入以核对安装记录。"))
        }
        return .init(label: ccText(count == 1 ? "1 component installed" : "\(count) components installed", "已安装 \(count) 个组件"))
    }

    var timeLabel: String? {
        guard let checkedAt else { return nil }
        guard let date = try? Date(checkedAt, strategy: .iso8601) else {
            return ccText("Last success unknown", "最近成功时间未知")
        }
        let style = Date.FormatStyle().month().day().hour().minute().locale(L10n.locale)
        let dateText = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
            ? date.formatted(style) : date.formatted(style.year())
        return ccText("Last success ", "最近成功 ") + dateText
    }
}

private struct CenterSourceSummary<Reload: View>: View {
    let width: CGFloat
    let reload: Reload
    @Environment(CenterModel.self) private var model
    @Environment(CenterMedia.self) private var media
    @Environment(\.desktopTypography) private var type
    @Environment(\.desktopPalette) private var palette

    private var local: Bool { model.workspace.isLocalMode }
    private var thisMac: String { model.workspace.isPreview ? "Mac" : model.workspace.deviceName }
    private var stacked: Bool { width < type.uiSize * 28 }

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                             : AnyLayout(HStackLayout(spacing: 16))
        layout {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: local ? thisMac : model.hostName)
                    .desktopUIFont(.title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Label(local ? ccText("Connected to this Mac", "已连接本机") : ccText("Connected to remote host", "已连接远程主机"),
                      systemImage: "checkmark.circle")
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Text(ccText("The host installs and updates components for the whole workspace. Access is set per Area.",
                            "主机为整个工作区安装和更新组件，各领域单独设置使用权限。"))
                    .desktopUIFont(.body)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            reload.fixedSize()
        }
        Divider().overlay(palette.edge.color)
        let expiry = try? Date(model.catalog?.text("expiresAt") ?? "", strategy: .iso8601)
        TimelineView(.explicit([Date.distantPast] + (expiry.map { [$0] } ?? []))) { _ in
            sourceRow(ccText("Signed catalog", "官方签名目录"),
                      .catalog(model.catalog, loading: model.loading, readOnly: model.readOnly, now: Date()))
        }
        if let catalog = model.catalog {
            Divider().overlay(palette.edge.color)
            sourceRow(ccText("Website content", "官网资料"),
                      .website(supported: catalog["centerVersion"]?.intValue == 1,
                               loading: media.loading || model.loading, failed: media.failed,
                               cached: media.cached, checkedAt: media.checkedAt,
                               matches: media.index?.items("entries").count, total: catalog.items("entries").count))
        }
        Divider().overlay(palette.edge.color)
        sourceRow(ccText("Workspace records", "工作区安装记录"),
                  .installations(model.client.catalog, loading: model.loading))
        Divider().overlay(palette.edge.color)
        DisclosureGroup(ccText("Source details", "来源详情")) {
            details
        }
        .desktopUIFont(.body)
        .accessibilityIdentifier("component-center-source-details")
    }

    private func sourceRow(_ title: String, _ status: CenterSourceStatus) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                             : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 16))
        return layout {
            Text(verbatim: title).desktopUIFont(.body, weight: .medium)
                .frame(width: stacked ? nil : width * 0.25, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                if status.checkedAt != nil {
                    Text(verbatim: status.label)
                        .desktopUIFont(.callout, weight: .medium)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .foregroundStyle(palette.hover.foreground)
                        .background(palette.hover.background, in: RoundedRectangle(cornerRadius: 5))
                } else {
                    Text(verbatim: status.label).desktopUIFont(.body, monospacedDigit: true)
                }
                if let hint = status.warning {
                    Label(hint, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                }
                if let time = status.timeLabel {
                    Text(verbatim: time).desktopUIFont(.callout, monospacedDigit: true)
                        .foregroundStyle(DesktopSecondary())
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func fact(_ title: String, _ value: String) -> some View {
        CenterDetailFact(label: title, value: value, width: max(1, width - 20))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !local {
                fact(ccText("This Mac", "本机"), thisMac)
                fact(ccText("Host address", "主机地址"), model.workspace.address)
            }
            if let id = model.client.catalog?["workspaceID"]?.stringValue {
                fact(ccText("Workspace ID", "工作区 ID"), id)
            }
            if let revision = model.catalog?["catalogRevision"]?.intValue {
                fact(ccText("Catalog revision", "目录修订号"), String(revision))
            }
            if let stamp = model.catalog?["checkedAt"]?.stringValue, !stamp.isEmpty {
                fact(ccText("Catalog verified", "目录核验时间"), stamp)
            }
            if let stamp = model.catalog?["expiresAt"]?.stringValue, !stamp.isEmpty {
                fact(ccText("Catalog expires", "目录过期时间"), stamp)
            }
            if media.index != nil && !media.checkedAt.isEmpty {
                fact(ccText("Website checked", "官网资料检查时间"), media.checkedAt)
            }
            if let error = model.failure ?? model.catalog?["reason"]?.stringValue, !error.isEmpty {
                fact(ccText("Catalog issue", "目录异常"), L10n.error(error))
            }
            fact(ccText("Verification", "核验范围"),
                 ccText("The host verifies component identities, versions, compatibility, permissions and packages.",
                        "主机核验组件身份、版本、兼容性、权限声明和安装包。"))
            fact(ccText("Website", "官网"),
                 ccText("Descriptions, examples and changes come from each release and its translations.",
                        "介绍、示例和更新日志来自对应版本的说明和译文。"))
            fact(ccText("Workspace", "工作区"),
                 ccText("The workspace provides installed versions, pending updates, Area membership and access.",
                        "工作区提供已安装版本、待处理更新、加入的领域和实际授权。"))
        }
    }
}

private struct CenterInstalledRow: View {
    let item: CenterItem
    let width: CGFloat
    let first: Bool
    @Environment(CenterModel.self) private var model
    @ViewState private var expanded = false

    private var membershipKnown: Bool {
        model.client.supportsMembership && item.installation?["memberAreas"]?.arrayValue != nil
    }

    private var areas: [Area] {
        guard membershipKnown, let package = item.installation else { return [] }
        let members = Set(package.strings("memberAreas"))
        return model.workspace.state.areas.filter { members.contains($0.id.uuidString) }
    }

    private var subtitle: String {
        guard let package = item.installation else { return "" }
        var labels = [String]()
        let version = package["manifest"]?.text("version") ?? ""
        if !version.isEmpty { labels.append(version) }
        if !package.isOfficial { labels.append(package.text("source") == "github" ? "GitHub" : ccText("Local", "本地")) }
        if package.flag("invalid") { labels.append(ccText("Needs repair", "需要修复")) }
        if package.flag("incompatible") { labels.append(ccText("Incompatible", "不兼容")) }
        if item.requiresUpdateReview { labels.append(ccText("Review required", "待复核")) }
        else if item.needsUpdate { labels.append(ccText("Update available", "有更新")) }
        if !membershipKnown {
            labels.append(ccText("Area membership unknown", "领域成员状态未知"))
        } else if package.items("memberAreas").isEmpty {
            labels.append(ccText("Not in an Area", "尚未加入领域"))
        } else {
            var names = areas.map(\.name)
            if !expanded, !model.client.componentsAlwaysOn, !package.items("pausedMemberAreas").isEmpty {
                labels.append(ComponentClient.hostUpdateHint)
            }
            if names.count < package.items("memberAreas").count { names.append(ccText("Unknown Area", "未知领域")) }
            if !expanded || areas.isEmpty {
                labels.append(ccText("Added to ", "已加入") + names.joined(separator: ccText(", ", "、")))
            } else if names.count > areas.count {
                labels.append(ccText("Unknown Area", "未知领域"))
            }
        }
        return labels.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CenterRow(item: item, width: width, first: first, subtitle: subtitle,
                      small: width <= 600, expansion: areas.isEmpty ? nil : $expanded, installedList: true)
            if expanded, let package = item.installation {
                ForEach(areas) { area in
                    CenterMembershipFact(package: package, area: area, width: width)
                }
                .padding(.bottom, 8)
            }
        }
    }
}

private struct CenterMembershipFact: View {
    let package: ComponentJSON
    let area: Area
    let width: CGFloat
    @Environment(CenterModel.self) private var model
    @Environment(\.centerAreaClient) private var factory
    @ViewState private var client: ComponentClient?
    @ViewState private var pending: [ComponentJSON]?

    private var scope: CenterManagementScope? {
        CenterManagementScope(package, host: .current(model.workspace), client: model.client)
    }

    private var status: String {
        guard let client, model.connected, client.area == area.id,
              scope?.matches(host: .current(model.workspace), client: client) == true else {
            return CenterAreaStatus.unknown.label
        }
        return CenterAreaStatus.verified(package, client: client, pending: pending).label
    }

    var body: some View {
        let inset: CGFloat = width > 450 ? 56 : 0
        CenterDetailFact(label: area.name, value: status, width: width - inset)
            .padding(.leading, inset)
            .task(id: scope) {
                client?.invalidate()
                pending = nil
                guard let scope else { return }
                let areaClient = factory?.make(area.id) ?? ComponentClient(workspace: model.workspace, area: area.id)
                client = areaClient
                await areaClient.refresh()
                guard !Task.isCancelled, areaClient.area == area.id,
                      scope.matches(host: .current(model.workspace), client: areaClient) else { return }
                let rows = try? await CenterAreaStatus.pending(areaClient)
                guard !Task.isCancelled, client === areaClient else { return }
                pending = rows
            }
            .onDisappear { client?.invalidate() }
    }
}
