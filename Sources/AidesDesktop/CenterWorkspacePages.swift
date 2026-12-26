import AidesCore
import SwiftUI

/// Read-only workspace projections. Neither visiting this page nor expanding a
/// membership starts a scan, installs a version, or enables an Area.
struct CenterWorkspacePages: View {
    let width: CGFloat
    @Environment(CenterModel.self) private var model
    @Environment(CenterMedia.self) private var media
    @Environment(\.desktopTypography) private var type
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        Group {
            if model.page == .sources {
                sources
            } else if !model.connected {
                empty(ccText("Reconnect in Settings → Server to manage components.",
                             "请在设置 → 服务器中重新连接，然后管理组件。"))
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
            .buttonStyle(.desktopFlat).disabled(!model.connected || model.loading || model.checking)
    }

    @ViewBuilder private var installed: some View {
        let items = model.installed
        if items.isEmpty {
            empty(ccText("No components installed", "尚未安装组件"), browse: true)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                let count = items.count
                let total = ccText(count == 1 ? "1 component installed" : "\(count) components installed", "已安装 \(count) 个组件")
                Text(verbatim: model.hostName + " · " + total)
                    .desktopUIFont(.body, monospacedDigit: true).foregroundStyle(DesktopSecondary())
                    .padding(.top, 3).padding(.bottom, 17)
                ForEach(items) { item in
                    CenterInstalledRow(item: item, width: width, first: item.id == items.first?.id)
                }
            }
        }
    }

    private var updates: some View {
        let official = model.installed.filter { $0.installation?.isOfficial == true }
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
            return ccText("Previous result · ", "上次检查 · ") + row.updateDescription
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
                    Text(verbatim: status.detail).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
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
                .help(ccText("Checks all official installations. Compatible automatic updates may be installed.",
                             "检查所有官方安装。采用自动策略的组件可能会安装兼容更新。"))
                .accessibilityIdentifier("component-center-check-updates")
            }
        }
        .padding(19).frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.sidebar.color, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func heading(_ title: String) -> some View {
        Text(verbatim: title).desktopUIFont(.title3, weight: .semibold)
            .accessibilityAddTraits(.isHeader).padding(.bottom, 8)
    }

    private func fact(_ title: String, _ value: String) -> some View {
        CenterDetailFact(label: title, value: value, width: width)
    }

    private func sourceTime(_ stamp: String) -> String {
        guard let date = try? Date(stamp, strategy: .iso8601) else {
            return ccText("Last success unknown", "最近成功时间未知")
        }
        return ccText("Last success ", "最近成功 ") + date.formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale))
    }

    private var catalogState: String {
        guard let catalog = model.catalog else { return ccText("Catalog unavailable", "目录不可用") }
        let state: String
        if catalog.flag("cached") { state = ccText("Read-only cache", "只读缓存") }
        else if model.readOnly { state = ccText("Read only · Check server compatibility", "只读 · 请核对服务器兼容性") }
        else { state = ccText("Verified", "已核验") }
        return state + " · " + sourceTime(catalog.text("checkedAt"))
    }

    private var contentState: String {
        if model.catalog == nil { return ccText("Catalog unavailable", "目录不可用") }
        guard model.catalog?["centerVersion"]?.intValue == 1 else {
            return ccText("Not supported by this host", "当前主机不支持官网资料")
        }
        if media.failed { return ccText("Unavailable · Using catalog text", "暂不可用 · 使用目录文案") }
        guard media.index != nil else { return ccText("Not loaded", "尚未载入") }
        return (media.cached ? ccText("Cached", "缓存") : ccText("Loaded", "已载入")) + " · " + sourceTime(media.checkedAt)
    }

    private var sources: some View {
        let local = model.workspace.isLocalMode
        let kind = local ? ccText("Local", "本机") : ccText("Remote", "远程")
        let connection = model.connected ? ccText("Connected", "已连接") : ccText("Disconnected", "未连接")
        return VStack(alignment: .leading, spacing: 21) {
            VStack(alignment: .leading, spacing: 0) {
                heading(ccText("Current workspace", "当前工作区"))
                fact(ccText("Server", "主机"), [model.hostName, kind, connection].joined(separator: " · "))
                Divider()
                fact(ccText("This Mac", "本机"), model.workspace.isPreview ? "Mac" : model.workspace.deviceName)
                Divider()
                fact(ccText("Installation scope", "安装范围"),
                     ccText("The host installs and updates components for the workspace. Choose an Area to review and enable access.",
                            "由工作区主机安装和更新组件。选择领域后，核对并启用所需权限。"))
            }
            VStack(alignment: .leading, spacing: 0) {
                heading(ccText("Where component information comes from", "组件资料从哪里来"))
                fact(ccText("Signed catalog", "官方签名目录"), catalogState + "\n" +
                     ccText("The App Server verifies identities, versions, compatibility, permissions and packages.",
                            "App Server 验证组件身份、版本、兼容性、权限声明和安装包。"))
                Divider()
                fact(ccText("Website content", "官网内容"), contentState + "\n" +
                     ccText("Descriptions, examples and changes come from the corresponding release and its translations.",
                            "介绍、示例和更新日志来自对应发布版本的说明和译文。"))
                Divider()
                fact(ccText("Workspace", "当前工作区"),
                     ccText("The workspace provides installed versions, pending updates, Area membership and access.",
                            "工作区提供已安装版本、待处理更新、加入的领域和实际授权。"))
                Divider()
                fact(ccText("While offline", "离线时"),
                     ccText("A previously verified catalog can be browsed. Reconnect and refresh before installing or updating.",
                            "可浏览上次验证的目录。恢复连接并重新验证后才能安装或更新。"))
            }
            if model.connected {
                DisclosureGroup(ccText("Technical details", "技术详情")) {
                    if let id = model.client.catalog?["workspaceID"]?.stringValue { fact(ccText("Workspace", "工作区"), id) }
                    if !local { fact(ccText("App Server", "App Server"), model.workspace.address) }
                    if let revision = model.catalog?["catalogRevision"]?.intValue {
                        fact(ccText("Catalog revision", "目录修订号"), String(revision))
                    }
                }
                reload
            }
        }
        .padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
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
        var labels = [package["manifest"]?.text("version") ?? ""]
        if !package.isOfficial { labels.append(package.text("source") == "github" ? "GitHub" : ccText("Local", "本地")) }
        if package.flag("invalid") { labels.append(ccText("Needs repair", "需要修复")) }
        if package.flag("incompatible") { labels.append(ccText("Incompatible", "不兼容")) }
        if item.requiresUpdateReview { labels.append(ccText("Review required", "待复核")) }
        if !membershipKnown {
            labels.append(ccText("Area membership unknown", "领域成员状态未知"))
        } else if package.items("memberAreas").isEmpty {
            labels.append(ccText("Not in an Area", "尚未加入领域"))
        } else {
            let paused = Set(package.strings("pausedMemberAreas"))
            var names = areas.map { area in
                area.name + (paused.contains(area.id.uuidString) ? ccText(" (paused)", "（已暂停）") : "")
            }
            if names.count < package.items("memberAreas").count { names.append(ccText("Unknown Area", "未知领域")) }
            labels.append(ccText("Added to ", "已加入") + names.joined(separator: ccText(", ", "、")))
        }
        return labels.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CenterRow(item: item, width: width, first: first, subtitle: subtitle,
                      small: width <= 600, expansion: areas.isEmpty ? nil : $expanded)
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
              scope?.matches(host: .current(model.workspace), client: client) == true, let pending else {
            return CenterAreaStatus.unknown.label
        }
        return CenterAreaStatus.resolve(package, client: client, pending: pending).label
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
