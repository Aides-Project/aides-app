import AidesCore
import SwiftUI

/// Opening or scrolling to this card never requests data from Sentry.
struct SentryTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    @ViewState private var showingDetails = false
    @ViewState private var visible = false
    @ViewState private var session = SentryTileSession()
    @ViewState private var work: Task<Void,Never>?

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    private var focus: SentryTileFocus? {
        if let id = workspace.currentWorkspaceID, client.catalog?["workspaceID"] != .string(id.uuidString) { return nil }
        return SentryTileFocus(client,widget:binding,device:workspace.deviceID,connection:workspace.connectionRevision,
                               online:online,active:active && phase == .active,visible:visible)
    }

    private func clear() {
        showingDetails = false
        work?.cancel()
        work = nil
        session.clear()
    }

    private func read(_ expected: SentryTileFocus) {
        guard focus == expected, work == nil else { return }
        work = Task {
            guard !Task.isCancelled, focus == expected else { return }
            await session.read(client,widget:binding,current:{ focus == expected ? expected : nil })
            if !Task.isCancelled { work = nil }
        }
    }

    var body: some View {
        let grant = focus
        let deadline = session.deadline
        let package = client.installations.first(where:{ $0["id"] == binding["installation"] })
        let copy = ComponentCopy(tables:package?["locales"]?.objectValue ?? [:],preferences:client.componentPreferences)
        let chinese = copy.controlLanguage == .simplifiedChinese
        let check = copy.message("tile.check") ?? (chinese ? "查看每周趋势" : "Check weekly trend")
        let alias = binding["widgetLayout"]?.text("name").trimmed ?? ""
        let name = widgetTitle ?? (alias.isEmpty ? copy.message("widget.sentry.name") ?? title : alias)
        let result = session.result(for: grant)
        let model = Self.widgetFace(title: name, size: size, presentation: presentation, chinese: chinese,
                                    online: online, active: visible && active && phase == .active,
                                    grant: grant, result: result)
        WidgetFace(model: model, open: openView(grant)) {
            if let grant {
                let info = L10n.text("Source details")
                Button { showingDetails = focus == grant } label: {
                    Label(info, systemImage: "info.circle")
                        .frame(minWidth: 20, minHeight: 20).contentShape(.rect)
                }
                .help(info)
                .accessibilityIdentifier("sentry-trend-details")
                .desktopPopover(isPresented: $showingDetails) {
                    if focus == grant { details(grant, chinese: chinese) }
                }
                Button { read(grant) } label: {
                    Text(verbatim: chinese ? "查看" : "Check")
                        .desktopUIFont(.callout, weight: .medium)
                        .frame(minHeight: 20).contentShape(.rect)
                }
                .disabled(result == .loading || result?.limited == true)
                .help(check)
                .accessibilityLabel(Text(verbatim: check))
                .accessibilityIdentifier("sentry-trend-read")
            }
        }
        .privacySensitive()
        .onScrollVisibilityChange(threshold:0.01) { shown in
            if !shown { clear() }
            visible = shown
        }
        .onDisappear { clear() }
        .onChange(of:grant) { clear() }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled, session.deadline == deadline { clear() }
        }
    }

    private func openView(_ grant: SentryTileFocus?) -> (() -> Void)? {
        guard let grant, grant.canOpen(client, widget: binding) else { return nil }
        return {
            guard focus == grant, grant.canOpen(client, widget: binding) else { return }
            clear()
            _ = navigate("sentry")
        }
    }

    private func details(_ grant: SentryTileFocus, chinese: Bool) -> some View {
        let scope = grant.access.resource.components(separatedBy: "/")
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: grant.access.label).desktopUIFont(.headline)
            Text(verbatim: chinese ? "组织 \(scope[0])" : "Organization \(scope[0])")
            Text(verbatim: chinese ? "项目 \(scope[1])" : "Project \(scope[1])")
            Text(verbatim: chinese ? "环境 \(scope[2])" : "Environment \(scope[2])")
            Text(verbatim: chinese ? "按 UTC 比较最近及此前各 7 天。每段时间统计当时出现且至今仍未解决的不同问题。" :
                "Last 7 days vs. prior 7 in UTC. Each counts distinct issues seen then that remain unresolved now.")
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if !grant.canOpen(client, widget: binding) {
                Text(verbatim: chinese ? "请在领域设置中为 Sentry 页面选择同一连接、项目和环境。" :
                    "In Area Settings, use the same connection, project and environment for the Sentry view.")
            }
            if case .received(let trend) = session.result(for: grant) {
                SentryTileSummary(trend: trend, chinese: chinese)
            }
        }
    }

    static func widgetFace(title: String, size: WidgetGridSize, presentation: WidgetPresentation?, chinese: Bool,
                           online: Bool, active: Bool, grant: SentryTileFocus?,
                           result: SentryTileSession.State?) -> WidgetFaceModel {
        func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state,
                            message: message ?? state.caption(chinese: chinese), presentation: presentation)
        }
        guard online else { return status(.offline, chinese ? "请重新连接工作区。" : "Reconnect the workspace.") }
        guard active else { return status(.loading) }
        guard let grant else {
            return status(.denied, chinese ? "请在领域设置中授权项目、环境与趋势读取。" :
                            "Allow trend reads for this project and environment in Area Settings.")
        }
        // Only the authorized Sentry scope, never an optional linked repository or deployment.
        let scope = grant.access.resource.components(separatedBy: "/")
        let context = chinese ? "项目 \(scope[1]) / \(scope[2])" : "Project \(scope[1]) / \(scope[2])"
        switch result {
        case nil:
            return status(.empty, (chinese ? "查看每周趋势" : "Check weekly trend") + "\n" + context)
        case .loading: return status(.loading)
        case .failure(let message): return status(.error, message)
        case .received(let trend):
            switch trend.outcome {
            case let .counts(current, previous, delta):
                let change = (delta > 0 ? "+" : "") + String(delta)
                let rows = [
                    WidgetFaceRow(title: chinese ? "近 7 天未解决" : "Unresolved (7d)", value: String(current),
                                  detail: context),
                    WidgetFaceRow(title: chinese ? "此前 7 天" : "Prior 7 days", value: String(previous)),
                    WidgetFaceRow(title: chinese ? "变化" : "Change", value: change),
                    WidgetFaceRow(title: chinese ? "更新于" : "Updated",
                                  value: String(trend.fetched.ISO8601Format().prefix(16)).replacingOccurrences(of: "T", with: " ") + " UTC")
                ]
                return WidgetFaceModel(title: title, size: size, rows: rows, presentation: presentation)
            case .empty: return status(.empty, chinese ? "暂无可比较的数据。" : "No comparison available.")
            case .partial: return status(.error, chinese ? "扫描不完整，问题数未知。" : "Incomplete scan. Counts unknown.")
            case .offline: return status(.offline, chinese ? "Sentry 离线。" : "Sentry offline.")
            case .forbidden: return status(.denied, chinese ? "请检查事件读取权限。" : "Review event read access.")
            case .rateLimited(let seconds):
                return status(.error, chinese ? "请求受限。\(seconds) 秒后重试。" : "Rate limited. Retry after \(seconds) s.")
            case .unavailable: return status(.error, chinese ? "趋势暂不可用。" : "Trend unavailable.")
            }
        }
    }
}

struct SentryTileSummary: View {
    let trend: SentryTileTrend
    let chinese: Bool

    private func stamp(_ date: Date) -> String {
        let locale = Locale(identifier:chinese ? "zh-Hans" : "en")
        return date.formatted(Date.FormatStyle(date:.numeric,time:.standard,locale:locale,timeZone:.gmt))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            switch trend.outcome {
            case let .counts(current,previous,delta):
                Text(verbatim:String(current)).desktopUIFont(.largeTitle,weight:.semibold).monospacedDigit()
                    .accessibilityLabel(Text(verbatim:chinese ? "本期 \(current)" : "Current \(current)"))
                let change = (delta > 0 ? "+" : "") + String(delta)
                NativeReportLine {
                    Text(verbatim:chinese ? "上期 \(previous)" : "Previous \(previous)")
                    Text(verbatim:chinese ? "变化 \(change)" : "Change \(change)")
                }.desktopUIFont(.callout).monospacedDigit()
            case .partial:
                Text(verbatim:chinese ? "结果不完整，问题数未知。请在页面中缩短查询时段。" :
                    "Incomplete scan. Counts unknown. Try a shorter period in the view.")
            case .empty:
                Text(verbatim:chinese ? "暂无可比较的数据。请检查项目与环境。" : "No comparison. Check the project and environment.")
            case .rateLimited(let seconds):
                Text(verbatim:chinese ? "请求受限。请在 \(seconds) 秒后重试。" : "Rate limit reached. Retry after \(seconds) s.")
            case .offline:
                Text(verbatim:chinese ? "Sentry 离线，请恢复连接后重试。" : "Sentry offline. Reconnect and retry.")
            case .forbidden:
                Text(verbatim:chinese ? "请检查账户的事件读取权限。" : "Review event read access in Accounts.")
            case .unavailable:
                Text(verbatim:chinese ? "趋势暂不可用，请稍后重试。" : "Trend unavailable. Retry later.")
            }
            Text(verbatim:"\(stamp(trend.start)) – \(stamp(trend.end)) UTC").desktopUIFont(.caption)
            Text(verbatim:(chinese ? "更新于 " : "Updated ") + stamp(trend.fetched) + " UTC")
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        .fixedSize(horizontal:false,vertical:true)
        .accessibilityElement(children:.combine)
    }
}
