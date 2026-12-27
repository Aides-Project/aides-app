import AidesCore
import SwiftUI

/// The dashboard never runs a provider query on mount or on focus changes.
struct AnalyticsTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.analyticsTileFocus) private var focus
    @Environment(\.accountNavigation) private var accountNavigation
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @ViewState private var visible = false
    @ViewState private var session = ServiceWidgetSession()
    @ViewState private var work: Task<Void, Never>?
    @ViewState private var missingView = false

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    private var access: AnalyticsTileAccess? {
        guard let workspaceID = workspace.currentWorkspaceID,
              client.catalog?["workspaceID"] == .string(workspaceID.uuidString) else { return nil }
        return AnalyticsTileAccess(client, widget: binding, device: workspace.deviceID, connection: workspace.connectionRevision,
                                   online: online, active: active && phase == .active, visible: visible)
    }

    private var copy: ComponentCopy {
        let item = client.installations.first { $0["id"] == binding["installation"] }
        return ComponentCopy(tables: item?["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
    }

    private func label(_ english: String, _ chinese: String) -> String {
        copy.controlLanguage == .simplifiedChinese ? chinese : english
    }

    private func clear() {
        work?.cancel()
        work = nil
        missingView = false
        session.clear()
    }

    private func read(_ grant: AnalyticsTileAccess) {
        guard !session.busy, grant == access else { return }
        clear()
        work = Task {
            await session.load(client, binding: binding, validate: grant.validate,
                               scope: { access == grant ? grant.lease : nil })
        }
    }

    private func open(_ grant: AnalyticsTileAccess, report: AnalyticsTileReport) {
        guard access == grant, grant.report(in: session) == report, let focus,
              focus.stage(binding, session: session, access: grant, client: client), navigate(grant.source) else {
            focus?.keepOnly(nil)
            missingView = true
            return
        }
        clear()
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: title).desktopUIFont(.title3, weight: .semibold).accessibilityAddTraits(.isHeader)
            if !online {
                Text(ExternalServiceState.offline.message).foregroundStyle(DesktopSecondary())
            } else if let grant {
                let ga = grant.source == "ga4"
                Text(verbatim: grant.resource).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                Text(verbatim: ga ? label("GA4 organic Google sessions", "GA4 的 Google 自然搜索会话数")
                     : label("Final Search Console web clicks", "Search Console 已定稿的网页搜索点击数"))
                    .desktopUIFont(.callout)
                if let report = grant.report(in: session) {
                    AnalyticsTileSummary(report: report, chinese: copy.controlLanguage == .simplifiedChinese)
                    Button(label("Open report with these dates", "按相同日期打开报表")) { open(grant, report: report) }
                        .accessibilityIdentifier("analytics-open-" + grant.source)
                    if missingView {
                        Text(L10n.text("Choose a compatible view in Area Settings.")).foregroundStyle(DesktopWarning())
                    }
                } else if session.busy {
                    ProgressView().controlSize(.small).accessibilityLabel(label("Checking trend", "正在查询趋势"))
                } else if let message = session.failure {
                    Text(verbatim: message).foregroundStyle(DesktopWarning())
                } else if session.current(grant.lease), let snapshot = session.snapshot {
                    let issue = snapshot.data["report"].flatMap(ExternalServiceState.notice) ?? .unavailable
                    Text(verbatim: snapshot.failures.first ?? issue.message).foregroundStyle(DesktopWarning())
                } else {
                    let days = label("Two \(grant.days)-day periods", "连续两期，每期 \(grant.days) 天")
                    let end = ga ? label("Through yesterday in property time", "按属性时区截至昨天")
                                 : label("Through three days ago in Pacific time", "按太平洋时间截至三天前")
                    NativeReportLine {
                        Text(verbatim: days)
                        Text(verbatim: end)
                    }.desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                NativeReportLine {
                    if !session.busy {
                        Button(copy.message("tile.check") ?? label("Check trend", "查看趋势")) { read(grant) }
                            .accessibilityIdentifier("analytics-read-" + grant.source)
                    }
                    if session.busy || session.snapshot != nil {
                        Button(session.busy ? L10n.text("Cancel") : label("Hide", "隐藏")) { clear() }
                            .accessibilityIdentifier("analytics-clear-" + grant.source)
                    }
                }.buttonStyle(.desktopFlat)
            } else if visible && active && phase == .active {
                if let issue = client.accountIssue(for: binding) {
                    Text(verbatim: issue.reason).foregroundStyle(DesktopWarning())
                    if let accountNavigation, workspace.currentWorkspaceID == issue.workspace {
                        Button(L10n.text("Manage connection…")) {
                            guard online, workspace.currentWorkspaceID == issue.workspace,
                                  client.accountIssue(for: binding)?.connection == issue.connection else { return }
                            accountNavigation.open(issue.workspace, issue.connection)
                        }
                    }
                } else {
                    Text(label("In Area Settings, check the selected property, report permission and display access.",
                               "请在领域设置中核对所选属性、报表权限和展示授权。")).foregroundStyle(DesktopSecondary())
                }
            }
        }
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onScrollVisibilityChange(threshold: 0.01) { shown in
            if !shown { clear() }
            visible = shown
        }
        .onChange(of: grant) { clear() }
        .onDisappear { visible = false; clear() }
        .task(id: deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled { session.expire(at: deadline) }
        }
    }
}

struct AnalyticsTileSummary: View {
    let report: AnalyticsTileReport
    let chinese: Bool

    private var locale: Locale { Locale(identifier: chinese ? "zh-Hans" : "en") }

    private func period(_ value: AnalyticsTileReport.Period, label: String) -> some View {
        let count = value.count?.formatted(.number.locale(locale)) ?? (chinese ? "无数据" : "No data")
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label + "  " + count).desktopUIFont(.headline).monospacedDigit()
            Text(verbatim: value.start + " – " + value.end).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }.accessibilityElement(children: .combine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: report.zone).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            period(report.current, label: chinese ? "本期" : "Current")
            period(report.previous, label: chinese ? "前期" : "Previous")
            if let delta = report.delta {
                let amount = delta.formatted(.number.sign(strategy: .always(includingZero: false)).locale(locale))
                let change = (chinese ? "变化 " : "Change ") + amount
                if let fraction = report.relativeChange {
                    let percent = fraction.formatted(.percent.precision(.fractionLength(1)).locale(locale))
                    Text(verbatim: change + "  (" + percent + ")").monospacedDigit()
                } else {
                    Text(verbatim: change).monospacedDigit()
                    Text(chinese ? "基期为零，无法计算变化率。" : "Zero baseline. No percentage.")
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            } else if report.partial {
                Text(chinese ? "数据不完整，未计算变化。" : "Incomplete data. Change unavailable.").foregroundStyle(DesktopWarning())
                if report.sampled { Text(chinese ? "数据经过采样。" : "Sampled data.") }
                if report.thresholded { Text(chinese ? "部分值受阈值限制。" : "Thresholds may hide values.") }
                if report.otherRow { Text(chinese ? "其他行合并可能导致数据损失。" : "Grouped rows may hide values.") }
            } else {
                Text(chinese ? "两个周期均无实测值。" : "No measurements in either period.").foregroundStyle(DesktopSecondary())
            }
            let stamp = report.fetched.formatted(.dateTime.year().month().day().hour().minute().timeZone().locale(locale))
            Text(verbatim: (chinese ? "更新于 " : "Updated ") + stamp).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }
}
