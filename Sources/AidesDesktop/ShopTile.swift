import AidesCore
import SwiftUI

/// A manual, foreground projection. The generic service panel's mount and
/// refresh timer must never initiate a Shopify inventory read.
struct ShopTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.dashboardWidgetSize) private var widgetSize
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.shopTileFocus) private var focus
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @ViewState private var session = ServiceWidgetSession()
    @ViewState private var visible = false
    @ViewState private var unavailable = false
    @ViewState private var showingDetails = false
    @ViewState private var request: Request?

    private struct Request: Equatable {
        let access: ShopTileAccess
        let id = UUID()
    }

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    private var access: ShopTileAccess? {
        guard let workspaceID = workspace.currentWorkspaceID,
              client.catalog?["workspaceID"] == .string(workspaceID.uuidString) else { return nil }
        return ShopTileAccess(client,widget:binding,device:workspace.deviceID,connection:workspace.connectionRevision,
                              online:online,active:active && phase == .active,visible:visible)
    }

    private var copy: ComponentCopy {
        let item = client.installations.first { $0["id"] == binding["installation"] }
        return ComponentCopy(tables:item?["locales"]?.objectValue ?? [:],preferences:client.componentPreferences)
    }

    private func label(_ english: String, _ chinese: String) -> String {
        copy.controlLanguage == .simplifiedChinese ? chinese : english
    }

    private func clear() {
        request = nil
        showingDetails = false
        session.clear()
        unavailable = false
    }

    private func open(_ grant: ShopTileAccess) {
        guard grant == access, let focus, focus.stage(binding,access:grant,client:client), navigate("shopify") else {
            focus?.keepOnly(nil)
            unavailable = true
            showingDetails = grant == access
            return
        }
        clear()
    }

    private func check(_ grant: ShopTileAccess) {
        guard request == nil, !session.busy, grant == access else { return }
        clear()
        request = Request(access:grant)
    }

    private func openAction(_ grant: ShopTileAccess?) -> (() -> Void)? {
        guard let grant, client.pageDestination("shopify",from:binding) != nil else { return nil }
        return { open(grant) }
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        let face = ShopWidgetFace(title:widgetTitle ?? title, size:widgetSize, presentation:presentation,
                                  chinese:copy.controlLanguage == .simplifiedChinese)
        let model = face.model(online:online, foreground:visible && active && phase == .active,
                               configured:ShopTileFilter(binding["configuration"]) != nil,
                               grant:grant, session:session, checking:request != nil)
        WidgetFace(model:model, open:openAction(grant)) {
            if let grant {
                controls(grant)
            } else {
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
        }
        .privacySensitive()
        .onScrollVisibilityChange(threshold:0.01) { shown in
            visible = shown
            if !shown { clear() }
        }
        .onChange(of:grant) { clear() }
        .onDisappear { visible = false; clear() }
        .task(id:request) {
            guard let request, request.access == access, !Task.isCancelled else { return }
            await session.load(client,binding:binding,validate:request.access.filter.validate,
                               scope:{ access == request.access ? request.access.lease : nil })
            if request == self.request { self.request = nil }
        }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            guard !Task.isCancelled, session.deadline == deadline else { return }
            showingDetails = false
            request = nil
            session.expire(at:deadline)
        }
    }

    private var checkLabel: String {
        copy.message("tile.check") ?? label("Check first page", "检查第一页")
    }

    @ViewBuilder private func controls(_ grant: ShopTileAccess) -> some View {
        let info = label("Stock filter and source details", "库存筛选与来源详情")
        Button { showingDetails = access == grant } label: {
            Label(info,systemImage:"info.circle").frame(width:20,height:24).contentShape(.rect)
        }
        .help(info)
        .accessibilityIdentifier("shopify-tile-details")
        .desktopPopover(isPresented:$showingDetails) {
            if grant == access { details(grant) }
        }
        let checking = request != nil || session.busy
        if checking || (session.current(grant.lease) && session.snapshot != nil) {
            let hide = checking ? L10n.text("Cancel") : label("Hide", "隐藏")
            Button { clear() } label: {
                Label(hide,systemImage:checking ? "xmark.circle" : "eye.slash")
                    .frame(width:20,height:24).contentShape(.rect)
            }
            .help(hide)
            .accessibilityIdentifier("shopify-tile-clear")
        } else {
            let filter = grant.filter
            let scope = [grant.accountLabel, filter.shop,
                         label("Location #\(filter.location)", "地点 #\(filter.location)"),
                         label("Available < \(filter.threshold)", "可售少于 \(filter.threshold) 件")].joined(separator:"\n")
            Button { check(grant) } label: {
                Text(verbatim:label("Check", "检查")).desktopUIFont(.callout,weight:.medium)
                    .frame(minHeight:24).contentShape(.rect)
            }
            .help(Text(verbatim:checkLabel + "\n" + scope))
            .accessibilityLabel(Text(verbatim:checkLabel))
            .accessibilityHint(Text(verbatim:scope))
            .accessibilityIdentifier("shopify-tile-read")
        }
    }

    private func details(_ grant: ShopTileAccess) -> some View {
        let filter = grant.filter
        return VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(verbatim:filter.shop).desktopUIFont(.headline)
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
            Text(verbatim:grant.accountLabel)
            NativeReportLine {
                Text(label("Location #\(filter.location)","地点 #\(filter.location)"))
                Text(label("Available < \(filter.threshold)","可售少于 \(filter.threshold) 件"))
            }.desktopUIFont(.callout).monospacedDigit()
            NativeReportLine {
                Button(checkLabel) { check(grant) }.disabled(request != nil || session.busy)
                if let action = openAction(grant) {
                    Button(label("Open this stock filter","打开此库存筛选"),action:action)
                        .accessibilityIdentifier("shopify-tile-open")
                }
            }
            if unavailable || client.pageDestination("shopify",from:binding) == nil {
                Text(L10n.text("Choose a compatible view in Area Settings.")).foregroundStyle(DesktopSecondary())
            }
            if session.current(grant.lease), let snapshot = session.snapshot, snapshot.failures.isEmpty,
               let data = snapshot.data["low"], let stock = ShopTileStock(data,filter:filter) {
                rows(stock)
            }
        }.privacySensitive()
    }

    @ViewBuilder private func rows(_ stock: ShopTileStock) -> some View {
        let time = stock.asOf.formatted(.dateTime.locale(L10n.locale).month().day().hour().minute())
        Text(verbatim:stock.warehouse).desktopUIFont(.headline)
        NativeReportLine {
            Text(label("Updated \(time)", "更新于 \(time)"))
            Text(label("Checked \(stock.checked)", "已检查 \(stock.checked) 项"))
        }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        if stock.unknown > 0 || stock.untracked > 0 {
            NativeReportLine {
                if stock.unknown > 0 { Text(label("Missing quantities \(stock.unknown)", "数量缺失 \(stock.unknown) 项")) }
                if stock.untracked > 0 { Text(label("Untracked \(stock.untracked)", "未追踪 \(stock.untracked) 项")) }
            }.desktopUIFont(.caption).foregroundStyle(DesktopWarning())
        }
        if stock.variants.isEmpty {
            Text(label("No measured matches on this page.", "本页没有可确认的低库存项。")).foregroundStyle(DesktopSecondary())
        }
        ForEach(stock.variants) { row in
            VStack(alignment:.leading,spacing:2) {
                Text(verbatim:row.title).lineLimit(2)
                NativeReportLine {
                    Text(label("Available \(row.available)", "可售 \(row.available) 件"))
                    Text(verbatim:"#\(row.id)")
                }.monospacedDigit().foregroundStyle(DesktopSecondary()).desktopUIFont(.caption)
            }
            .accessibilityElement(children:.combine)
        }
        if stock.hasMore {
            Text(label("Partial results. Open the view to check each page.", "仅显示部分结果，请打开详情逐页核对。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
    }
}

/// Only a currently granted, explicitly fetched first page can supply rows.
/// Keep the page boundary visible even when the title is a user-defined alias.
@MainActor
struct ShopWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?
    let chinese: Bool

    private func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        .init(title:title, size:size, state:state,
              message:message ?? state.caption(chinese:chinese), presentation:presentation)
    }

    func model(online: Bool, foreground: Bool, configured: Bool, grant: ShopTileAccess?,
               session: ServiceWidgetSession, checking: Bool) -> WidgetFaceModel {
        guard online else { return status(.offline, ExternalServiceState.offline.message) }
        guard foreground else { return status(.loading) }
        guard configured else {
            return status(.setup, chinese ? "请在领域设置中检查店铺、地点编号与阈值。" :
                "Check shop, location ID and threshold in Area Settings.")
        }
        guard let grant else {
            return status(.denied, chinese ? "请在领域设置中检查店铺与库存权限。" :
                "Review shop and inventory access in Area Settings.")
        }
        guard !checking, !session.busy else { return status(.loading) }
        if let failure = session.failure {
            return status(session.deadline == nil ? .expired : .error, failure)
        }
        let filter = grant.filter
        guard let snapshot = session.snapshot else {
            let scope = chinese ? "第 1 页，可售少于 \(filter.threshold) 件" : "Page 1, available < \(filter.threshold)"
            return status(.empty, "\(scope)\n\(filter.shop)\n#\(filter.location)")
        }
        guard session.current(grant.lease) else { return status(.expired) }
        guard snapshot.failures.isEmpty, let data = snapshot.data["low"] else {
            return status(.error, snapshot.failures.first ?? ExternalServiceState.unavailable.message)
        }
        return result(data, filter:filter)
    }

    func result(_ data: ComponentJSON, filter: ShopTileFilter) -> WidgetFaceModel {
        guard let stock = ShopTileStock(data,filter:filter) else {
            if let issue = ExternalServiceState.notice(data), [.offline,.rateLimited].contains(issue) {
                return status(issue == .offline ? .offline : .error, issue.message)
            }
            return status(.error, ExternalServiceState.unavailable.message)
        }
        let partial = stock.hasMore || stock.unknown > 0 || stock.untracked > 0
        let warning = chinese ? "结果不完整" : "Partial results"
        guard !stock.variants.isEmpty else {
            let empty = chinese ? "第一页未查到可确认的低库存项。" : "No measured matches on page 1."
            return status(.empty, partial ? warning + "\n" + empty : empty)
        }
        let scope = chinese ? "第 1 页，可售 < \(filter.threshold)" : "Page 1, available < \(filter.threshold)"
        let count = stock.variants.count
        let total = chinese ? "低库存 \(count) 项" : "\(count) low"
        let time = stock.asOf.formatted(.dateTime.locale(Locale(identifier:chinese ? "zh-Hans" : "en"))
            .month().day().hour().minute())
        var rows = [WidgetFaceRow(title:scope,value:total,detail:"\(stock.warehouse), \(time)")]
        let limit = presentation?.maxRows(for:size) ?? WidgetPresentation.rowLimit(for:size)
        for row in stock.variants.prefix(limit - 1) {
            rows.append(WidgetFaceRow(title:row.title,value:chinese ? "\(row.available) 件" : "\(row.available) units",
                                      detail:"#\(row.id)"))
        }
        return .init(title:title, size:size, rows:rows, message:partial ? warning : nil, presentation:presentation)
    }
}
