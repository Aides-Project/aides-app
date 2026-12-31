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

    private var language: AppLanguage { copy.controlLanguage }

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

    private var checkLabel: String {
        copy.message("tile.check") ?? L10n.lookup("analytics.checkTrend", language: language)
    }

    private func model(_ grant: AnalyticsTileAccess?, report: AnalyticsTileReport?) -> WidgetFaceModel {
        let face = AnalyticsWidgetFace(title: dashboardTitle ?? title, size: size, presentation: presentation,
                                       language: language)
        guard online else { return face.status(.offline, ExternalServiceState.offline.message) }
        guard visible && active && phase == .active else { return face.status(.loading) }
        guard let grant else {
            return face.status(.denied, client.accountIssue(for: binding)?.reason ??
                L10n.lookup("analytics.propertyAccess", language: language))
        }
        if let report {
            return face.result(report, source: grant.source, resource: grant.resource, missingView: missingView)
        }
        if session.busy { return face.status(.loading, L10n.lookup("analytics.checkingTrend", language: language)) }
        if let message = session.failure { return face.status(.error, message) }
        if session.current(grant.lease), let snapshot = session.snapshot {
            let issue = snapshot.data["report"].flatMap(ExternalServiceState.notice) ?? .unavailable
            return face.status(.error, snapshot.failures.first ?? issue.message)
        }
        let metric = grant.source == "ga4" ? L10n.lookup("analytics.organicSessions", language: language)
                                           : L10n.lookup("analytics.webClicks", language: language)
        let days = L10n.plural("analytics.periodDays", count: grant.days, language: language)
        return face.status(.empty, "\(metric)\n\(days)\n\(grant.resource)")
    }

    @ViewBuilder private func details(for grant: AnalyticsTileAccess) -> some View {
        if access == grant {
            VStack(alignment: .leading, spacing: 9) {
                let ga = grant.source == "ga4"
                Text(verbatim: ga ? L10n.lookup("analytics.googleSessions", language: language)
                     : L10n.lookup("analytics.finalSearchClicks", language: language))
                    .desktopUIFont(.headline)
                Text(verbatim: grant.resource).foregroundStyle(DesktopSecondary())
                if let report = grant.report(in: session) {
                    AnalyticsTileSummary(report: report, language: language)
                    Button(L10n.lookup("analytics.openReport", language: language)) { open(grant, report: report) }
                        .accessibilityIdentifier("analytics-open-" + grant.source)
                    if missingView {
                        Text(L10n.text("Choose a compatible view in Area Settings.", language: language))
                            .foregroundStyle(DesktopWarning())
                    }
                    Button(checkLabel) { read(grant) }.accessibilityIdentifier("analytics-read-" + grant.source)
                } else {
                    Text(verbatim: L10n.plural("analytics.twoPeriods", count: grant.days, language: language))
                    Text(verbatim: ga ? L10n.lookup("analytics.throughYesterday", language: language)
                                     : L10n.lookup("analytics.throughThreeDaysAgo", language: language))
                }
            }
        }
    }

    @ViewBuilder private func controls(_ grant: AnalyticsTileAccess?, report: AnalyticsTileReport?) -> some View {
        if let grant {
            let info = L10n.lookup("analytics.details", language: language)
            Button { showingDetails.toggle() } label: {
                Label(info, systemImage: "info.circle").frame(width: 20, height: 24).contentShape(.rect)
            }
            .help(info)
            .desktopPopover(isPresented: $showingDetails) { details(for: grant) }
            if session.busy || report != nil {
                let hide = session.busy ? L10n.text("Cancel", language: language)
                                        : L10n.lookup("analytics.hide", language: language)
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
@MainActor
struct AnalyticsWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?
    let language: AppLanguage

    func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        .init(title: title, size: size, state: state, message: message,
              presentation: presentation, language: language)
    }

    func result(_ report: AnalyticsTileReport, source: String, resource: String, missingView: Bool) -> WidgetFaceModel {
        let locale = L10n.locale
        let metric = source == "ga4" ? L10n.lookup("analytics.organicSessions", language: language)
                                     : L10n.lookup("analytics.webClicks", language: language)
        let warning = missingView ? L10n.text("Choose a compatible view in Area Settings.", language: language) : nil
        if report.current.count == nil && report.previous.count == nil && !report.partial {
            return status(.empty, warning ?? L10n.lookup("analytics.noMeasurementsEither", language: language))
        }
        func period(_ name: String, _ value: AnalyticsTileReport.Period) -> WidgetFaceRow {
            let count = value.count?.formatted(.number.locale(locale)) ?? L10n.lookup("analytics.noData", language: language)
            return .init(title: name, value: count, detail: value.start + " – " + value.end)
        }
        var rows = [period(metric, report.current), period(L10n.lookup("analytics.previous", language: language), report.previous)]
        if let delta = report.delta {
            let change = delta.formatted(.number.sign(strategy: .always(includingZero: false)).locale(locale))
            let percent = report.relativeChange.map { $0.formatted(.percent.precision(.fractionLength(1)).locale(locale)) }
            let value = change + (percent.map { " (\($0))" } ?? "")
            rows.append(.init(title: L10n.lookup("analytics.change", language: language), value: value))
        }
        rows.append(.init(title: L10n.lookup("analytics.source", language: language), value: resource, detail: report.zone))
        let notice = report.partial ? L10n.lookup("analytics.incompleteData", language: language) : warning
        return .init(title: title, size: size, rows: rows, message: notice, presentation: presentation, language: language)
    }
}

struct AnalyticsTileSummary: View {
    let report: AnalyticsTileReport
    let language: AppLanguage

    private var locale: Locale { L10n.locale }

    private func period(_ value: AnalyticsTileReport.Period, label: String) -> some View {
        let count = value.count?.formatted(.number.locale(locale)) ?? L10n.lookup("analytics.noData", language: language)
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label + "  " + count).desktopUIFont(.headline).monospacedDigit()
            Text(verbatim: value.start + " – " + value.end).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }.accessibilityElement(children: .combine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: report.zone).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            period(report.current, label: L10n.lookup("analytics.current", language: language))
            period(report.previous, label: L10n.lookup("analytics.previous", language: language))
            if let delta = report.delta {
                let amount = delta.formatted(.number.sign(strategy: .always(includingZero: false)).locale(locale))
                if let fraction = report.relativeChange {
                    let percent = fraction.formatted(.percent.precision(.fractionLength(1)).locale(locale))
                    Text(verbatim: L10n.text("Change \(amount)  (\(percent))",
                                              id: "analytics.amountPercentChange", language: language))
                        .monospacedDigit()
                } else {
                    Text(verbatim: L10n.text("Change \(amount)", id: "analytics.amountChange", language: language))
                        .monospacedDigit()
                    Text(L10n.lookup("analytics.zeroBaseline", language: language))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            } else if report.partial {
                Text(L10n.lookup("analytics.changeUnavailable", language: language)).foregroundStyle(DesktopWarning())
                if report.sampled { Text(L10n.lookup("analytics.sampledNotice", language: language)) }
                if report.thresholded { Text(L10n.lookup("analytics.thresholds", language: language)) }
                if report.otherRow { Text(L10n.lookup("analytics.groupedRows", language: language)) }
            } else {
                Text(L10n.lookup("analytics.noMeasurementsEither", language: language))
                    .foregroundStyle(DesktopSecondary())
            }
            let stamp = report.fetched.formatted(.dateTime.year().month().day().hour().minute().timeZone().locale(locale))
            Text(verbatim: L10n.text("Updated \(stamp)", id: "analytics.updated", language: language))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }
}
