import AidesCore
import SwiftUI

/// The dashboard never runs a provider query on mount or on focus changes.
struct AnalyticsTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetTitle) private var dashboardTitle
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @ViewState private var showingDetails = false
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
        showingDetails = false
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

    private var checkLabel: String { copy.message("tile.check") ?? label("Check trend", "查看趋势") }

    private func model(_ grant: AnalyticsTileAccess?, report: AnalyticsTileReport?) -> WidgetFaceModel {
        let face = AnalyticsWidgetFace(title: dashboardTitle ?? title, size: size, presentation: presentation,
                                       chinese: copy.controlLanguage == .simplifiedChinese)
        guard online else { return face.status(.offline, ExternalServiceState.offline.message) }
        guard visible && active && phase == .active else { return face.status(.loading) }
        guard let grant else {
            return face.status(.denied, client.accountIssue(for: binding)?.reason ??
                label("Check property and report access in Area Settings.", "请在领域设置中核对属性和报表访问权限。"))
        }
        if let report {
            return face.result(report, source: grant.source, resource: grant.resource, missingView: missingView)
        }
        if session.busy { return face.status(.loading, label("Checking trend", "正在查询趋势")) }
        if let message = session.failure { return face.status(.error, message) }
        if session.current(grant.lease), let snapshot = session.snapshot {
            let issue = snapshot.data["report"].flatMap(ExternalServiceState.notice) ?? .unavailable
            return face.status(.error, snapshot.failures.first ?? issue.message)
        }
        let metric = grant.source == "ga4" ? label("Organic sessions", "自然搜索会话数") : label("Web clicks", "网页点击数")
        let days = label("2 × \(grant.days) days", "两期各 \(grant.days) 天")
        return face.status(.empty, "\(metric)\n\(days)\n\(grant.resource)")
    }

    @ViewBuilder private func details(for grant: AnalyticsTileAccess) -> some View {
        if access == grant {
            VStack(alignment: .leading, spacing: 9) {
                let ga = grant.source == "ga4"
                Text(verbatim: ga ? label("GA4 organic Google sessions", "GA4 的 Google 自然搜索会话数")
                     : label("Final Search Console web clicks", "Search Console 已定稿的网页搜索点击数"))
                    .desktopUIFont(.headline)
                Text(verbatim: grant.resource).foregroundStyle(DesktopSecondary())
                if let report = grant.report(in: session) {
                    AnalyticsTileSummary(report: report, chinese: copy.controlLanguage == .simplifiedChinese)
                    Button(label("Open report with these dates", "按相同日期打开报表")) { open(grant, report: report) }
                        .accessibilityIdentifier("analytics-open-" + grant.source)
                    if missingView {
                        Text(L10n.text("Choose a compatible view in Area Settings.")).foregroundStyle(DesktopWarning())
                    }
                    Button(checkLabel) { read(grant) }.accessibilityIdentifier("analytics-read-" + grant.source)
                } else {
                    Text(verbatim: label("Two \(grant.days)-day periods", "连续两期，每期 \(grant.days) 天"))
                    Text(verbatim: ga ? label("Through yesterday in property time", "按属性时区截至昨天")
                                     : label("Through three days ago in Pacific time", "按太平洋时间截至三天前"))
                }
            }
        }
    }

    @ViewBuilder private func controls(_ grant: AnalyticsTileAccess?, report: AnalyticsTileReport?) -> some View {
        if let grant {
            let info = label("Report details", "报表详情")
            Button { showingDetails.toggle() } label: {
                Label(info, systemImage: "info.circle").frame(width: 20, height: 24).contentShape(.rect)
            }
            .help(info)
            .desktopPopover(isPresented: $showingDetails) { details(for: grant) }
            if session.busy || report != nil {
                let hide = session.busy ? L10n.text("Cancel") : label("Hide", "隐藏")
                Button { clear() } label: {
                    Label(hide, systemImage: session.busy ? "xmark.circle" : "eye.slash")
                        .frame(width: 20, height: 24).contentShape(.rect)
                }
                .help(hide)
                .accessibilityIdentifier("analytics-clear-" + grant.source)
            } else {
                Button { read(grant) } label: {
                    Label(checkLabel, systemImage: "arrow.clockwise").frame(width: 20, height: 24).contentShape(.rect)
                }
                .help(checkLabel)
                .accessibilityIdentifier("analytics-read-" + grant.source)
            }
        } else if online, visible, active, phase == .active, let issue = client.accountIssue(for: binding),
                  let accountNavigation, workspace.currentWorkspaceID == issue.workspace {
            let manage = L10n.text("Manage connection…")
            Button {
                guard online, workspace.currentWorkspaceID == issue.workspace,
                      client.accountIssue(for: binding)?.connection == issue.connection else { return }
                accountNavigation.open(issue.workspace, issue.connection)
            } label: {
                Label(manage, systemImage: "person.crop.circle").frame(width: 20, height: 24).contentShape(.rect)
            }
            .help(manage)
        }
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        let report = grant?.report(in: session)
        let navigateToReport: (() -> Void)? = report.flatMap { value in
            grant.map { current in { open(current, report: value) } }
        }
        WidgetFace(model: model(grant, report: report), open: navigateToReport) {
            controls(grant, report: report)
        }
        .privacySensitive()
        .onScrollVisibilityChange(threshold: 0.01) { shown in
            if !shown { clear() }
            visible = shown
        }
        .onChange(of: grant) { clear() }
        .onDisappear { visible = false; clear() }
        .task(id: deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled, session.deadline == deadline {
                showingDetails = false
                session.expire(at: deadline)
            }
        }
    }
}

/// Only validated provider totals reach this projection. The two periods
/// are aggregates, not daily measurements, so no interpolated series is drawn.
struct AnalyticsWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?
    let chinese: Bool

    func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        .init(title: title, size: size, state: state, message: message ?? state.caption(chinese: chinese),
              presentation: presentation)
    }

    func result(_ report: AnalyticsTileReport, source: String, resource: String, missingView: Bool) -> WidgetFaceModel {
        let locale = Locale(identifier: chinese ? "zh-Hans" : "en")
        let metric = source == "ga4" ? (chinese ? "自然搜索会话数" : "Organic sessions")
                                     : (chinese ? "网页点击数" : "Web clicks")
        let warning = missingView ? L10n.text("Choose a compatible view in Area Settings.") : nil
        if report.current.count == nil && report.previous.count == nil && !report.partial {
            return status(.empty, warning ?? (chinese ? "两个周期均无实测值。" : "No measurements in either period."))
        }
        func period(_ name: String, _ value: AnalyticsTileReport.Period) -> WidgetFaceRow {
            let count = value.count?.formatted(.number.locale(locale)) ?? (chinese ? "无数据" : "No data")
            return .init(title: name, value: count, detail: value.start + " – " + value.end)
        }
        var rows = [period(metric, report.current), period(chinese ? "前期" : "Previous", report.previous)]
        if let delta = report.delta {
            let change = delta.formatted(.number.sign(strategy: .always(includingZero: false)).locale(locale))
            let percent = report.relativeChange.map { $0.formatted(.percent.precision(.fractionLength(1)).locale(locale)) }
            rows.append(.init(title: chinese ? "变化" : "Change", value: change + (percent.map { " (\($0))" } ?? "")))
        }
        rows.append(.init(title: chinese ? "来源" : "Source", value: resource, detail: report.zone))
        let notice = report.partial ? (chinese ? "数据不完整" : "Incomplete data") : warning
        return .init(title: title, size: size, rows: rows, message: notice, presentation: presentation)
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
