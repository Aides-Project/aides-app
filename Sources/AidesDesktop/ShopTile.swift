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
    @Environment(\.shopTileFocus) private var focus
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @ViewState private var session = ServiceWidgetSession()
    @ViewState private var visible = false
    @ViewState private var unavailable = false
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
        session.clear()
        unavailable = false
    }

    private func open(_ grant: ShopTileAccess) {
        guard grant == access, let focus, focus.stage(binding,access:grant,client:client), navigate("shopify") else {
            focus?.keepOnly(nil)
            unavailable = true
            return
        }
        clear()
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        VStack(alignment:.leading,spacing:10) {
            HStack(alignment:.firstTextBaseline) {
                Text(verbatim:title).desktopUIFont(.title3,weight:.semibold)
                    .frame(maxWidth:.infinity,alignment:.leading)
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
            if !online {
                Text(ExternalServiceState.offline.message).foregroundStyle(DesktopSecondary())
            } else if let grant {
                controls(grant)
                if unavailable || client.pageDestination("shopify",from:binding) == nil {
                    Text(L10n.text("Choose a compatible view in Area Settings.")).foregroundStyle(DesktopSecondary())
                }
                if session.current(grant.lease), let snapshot = session.snapshot {
                    contents(snapshot,filter:grant.filter)
                } else if let failure = session.failure {
                    Text(verbatim:failure).foregroundStyle(DesktopWarning())
                }
            } else if visible && active && phase == .active {
                Text(label("Check the shop, location ID, threshold and inventory access in Area Settings.",
                           "请在领域设置中检查店铺、地点编号、阈值及库存权限。")).foregroundStyle(DesktopSecondary())
            }
        }
        .privacySensitive()
        .fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
        .onScrollVisibilityChange(threshold:0.01) { shown in
            visible = shown
            if !shown { clear() }
        }
        .onChange(of:grant) { clear() }
        .onDisappear { visible = false; clear() }
        .task(id:request) {
            guard let request, request.access == access, !Task.isCancelled else { return }
            await session.load(client,binding:binding,validate:request.access.filter.validate,
                               scope:{ access?.lease })
        }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled { session.expire(at:deadline) }
        }
    }

    @ViewBuilder private func controls(_ grant: ShopTileAccess) -> some View {
        let filter = grant.filter
        NativeReportLine {
            Text(verbatim:filter.shop)
            Text(verbatim:grant.accountLabel)
        }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        NativeReportLine {
            Text(label("Location #\(filter.location)","地点 #\(filter.location)"))
            Text(label("Available < \(filter.threshold)","可售少于 \(filter.threshold) 件"))
        }.desktopUIFont(.callout).monospacedDigit()
        NativeReportLine {
            Button(label("Check first page", "检查第一页")) {
                guard grant == access else { return }
                clear()
                request = Request(access:grant)
            }
            .disabled(session.busy)
            .accessibilityIdentifier("shopify-tile-read")
            if session.busy { ProgressView().controlSize(.small) }
            if session.busy || session.snapshot != nil {
                Button(session.busy ? L10n.text("Cancel") : label("Hide", "隐藏")) { clear() }
                    .accessibilityIdentifier("shopify-tile-clear")
            }
            if client.pageDestination("shopify",from:binding) != nil {
                Button(label("Open this stock filter","打开此库存筛选")) { open(grant) }
                    .accessibilityIdentifier("shopify-tile-open")
            }
        }.buttonStyle(.desktopFlat)
    }

    @ViewBuilder private func contents(_ snapshot: ServiceWidgetSession.Snapshot, filter: ShopTileFilter) -> some View {
        if let data = snapshot.data["low"], snapshot.failures.isEmpty {
            if let stock = ShopTileStock(data,filter:filter) {
                rows(stock)
            } else if let issue = ExternalServiceState.notice(data), [.offline,.rateLimited].contains(issue) {
                Text(issue.message).foregroundStyle(DesktopWarning())
            } else {
                Text(ExternalServiceState.unavailable.message).foregroundStyle(DesktopWarning())
            }
        } else {
            Text(snapshot.failures.first ?? ExternalServiceState.unavailable.message).foregroundStyle(DesktopWarning())
        }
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
        let limit = WidgetPresentation.rowLimit(for: widgetSize)
        ForEach(stock.variants.prefix(limit)) { row in
            VStack(alignment:.leading,spacing:2) {
                Text(verbatim:row.title).lineLimit(2)
                NativeReportLine {
                    Text(label("Available \(row.available)", "可售 \(row.available) 件"))
                    Text(verbatim:"#\(row.id)")
                }.monospacedDigit().foregroundStyle(DesktopSecondary()).desktopUIFont(.caption)
            }
            .accessibilityElement(children:.combine)
        }
        if stock.variants.count > limit {
            Text(label("Showing \(limit) of \(stock.variants.count) matches.", "仅显示本页 \(stock.variants.count) 项中的前 \(limit) 项。"))
                .desktopUIFont(.caption)
        }
        if stock.hasMore || stock.variants.count > limit {
            Text(label("Partial results. Open the view to check each page.", "仅显示部分结果，请打开详情逐页核对。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
    }
}
