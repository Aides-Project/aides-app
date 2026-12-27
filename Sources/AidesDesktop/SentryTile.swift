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
        let name = alias.isEmpty ? copy.message("widget.sentry.name") ?? title : alias
        let canOpen = grant?.canOpen(client,widget:binding) == true
        VStack(alignment:.leading,spacing:8) {
            if canOpen, let grant {
                Button {
                    guard focus == grant, grant.canOpen(client,widget:binding) else { return }
                    clear()
                    _ = navigate("sentry")
                } label: {
                    HStack(alignment:.firstTextBaseline) {
                        Text(verbatim:name).desktopUIFont(.title3,weight:.semibold)
                        Image(systemName:"chevron.right").accessibilityHidden(true)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(verbatim:chinese ? "打开同一项目和环境的七天筛选" : "Open this project and environment with the seven-day filter"))
                .accessibilityIdentifier("sentry-trend-open")
            } else {
                Text(verbatim:name).desktopUIFont(.title3,weight:.semibold)
            }
            if !online {
                Text(verbatim:chinese ? "工作区已离线，请重新连接。" : "Workspace offline. Reconnect to check the trend.")
            } else if let grant {
                let scope = grant.access.resource.components(separatedBy: "/")
                NativeReportLine {
                    Text(verbatim:chinese ? "组织 \(scope[0])" : "Organization \(scope[0])")
                    Text(verbatim:chinese ? "项目 \(scope[1])" : "Project \(scope[1])")
                    Text(verbatim:chinese ? "环境 \(scope[2])" : "Environment \(scope[2])")
                }.desktopUIFont(.callout)
                Text(verbatim:grant.access.label).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                Text(verbatim:chinese ? "按 UTC 比较最近及此前各 7 天。每段时间统计当时出现且至今仍未解决的不同问题。" :
                    "Last 7 days vs. prior 7 in UTC. Each counts distinct issues seen then that remain unresolved now.")
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if !canOpen {
                    Text(verbatim:chinese ? "请在领域设置中为 Sentry 页面选择同一连接、项目和环境。" :
                        "In Area Settings, use the same connection, project and environment for the Sentry view.")
                        .desktopUIFont(.caption)
                }
                let result = session.result(for:grant)
                if case .received(let trend) = result {
                    SentryTileSummary(trend:trend,chinese:chinese)
                } else if case .failure(let message) = result {
                    Text(verbatim:message).foregroundStyle(DesktopWarning())
                }
                if result == .loading {
                    ProgressView().controlSize(.small).accessibilityLabel(Text(verbatim:check))
                } else {
                    Button(check) { read(grant) }
                        .disabled(result?.limited == true)
                        .accessibilityIdentifier("sentry-trend-read")
                }
            } else if visible && active && phase == .active {
                Text(verbatim:chinese ? "请在领域设置中选择已授权的项目与环境，并允许读取趋势。" :
                    "In Area Settings, choose an authorized project and environment and allow trend reads.")
            }
        }
        .fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
        .buttonStyle(.desktopFlat)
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
