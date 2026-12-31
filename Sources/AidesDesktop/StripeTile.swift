import AidesCore
import SwiftUI

/// Only Check starts a read. The card has no timer, mount or reconnect
/// refresh. Scrolling it away cancels and forgets the in-memory response.
struct StripeTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var dashboardTitle
    @Environment(\.stripeTileFocus) private var focus
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @ViewState private var visible = false
    @ViewState private var session = ServiceWidgetSession()
    @ViewState private var work: Task<Void,Never>?
    @ViewState private var missingView = false
    @ViewState private var showingDetails = false

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    private var access: StripeTileAccess? {
        guard let id = workspace.currentWorkspaceID, client.catalog?["workspaceID"] == .string(id.uuidString)
        else { return nil }
        return StripeTileAccess(client,widget:binding,device:workspace.deviceID,connection:workspace.connectionRevision,
                                online:online,active:active && phase == .active,visible:visible)
    }

    private var copy: ComponentCopy {
        let item = client.installations.first { $0["id"] == binding["installation"] }
        return ComponentCopy(tables:item?["locales"]?.objectValue ?? [:],preferences:client.componentPreferences)
    }

    private var language: AppLanguage { copy.controlLanguage }

    private func clear() {
        work?.cancel()
        work = nil
        showingDetails = false
        session.clear()
        missingView = false
    }

    private func read(_ grant: StripeTileAccess) {
        guard work == nil, grant == access else { return }
        clear()
        work = Task {
            await session.load(client,binding:binding,validate:StripeTileReport.validate,
                               scope:{ access == grant ? grant.lease : nil })
            if !Task.isCancelled { work = nil }
        }
    }

    private func open(_ grant: StripeTileAccess, report: StripeTileReport) {
        guard grant == access, grant.report(in:session) == report, let focus,
              focus.stage(binding,session:session,access:grant,client:client), navigate("stripe") else {
            focus?.keepOnly(nil)
            missingView = true
            showingDetails = grant == access && grant.report(in: session) == report
            return
        }
        clear()
    }

    private var checkLabel: String {
        copy.message("tile.check") ?? L10n.text("Check overdue invoices", id: "stripe.check", language: language)
    }

    private func model(_ grant: StripeTileAccess?, report: StripeTileReport?) -> WidgetFaceModel {
        // The dashboard may disambiguate duplicate titles with private account
        // identifiers. Only accept the local nickname or the package label.
        let name = binding["widgetLayout"]?.text("name").trimmed ?? ""
        let base = name.isEmpty ? client.entryTitle(binding) : name
        let face = StripeWidgetFace(title: StripeWidgetFace.safeTitle(dashboardTitle ?? title, base: base,
            fallback: copy.message("widget.overdue.name") ?? L10n.text("Stripe overdue invoices", id: "stripe.title", language: language)),
            size: size, presentation: presentation, language: language)
        guard online else { return face.status(.offline, ExternalServiceState.offline.message) }
        guard visible && active && phase == .active else { return face.status(.loading) }
        guard let grant else {
            return face.status(.denied, L10n.text("Check sandbox access in Area Settings.", id: "stripe.access", language: language))
        }
        if let report { return face.result(report) }
        if work != nil { return face.status(.loading, L10n.text("Checking invoices…", id: "stripe.loading", language: language)) }
        if let failure = session.failure { return face.status(.error, failure) }
        if session.current(grant.lease), let snapshot = session.snapshot {
            let data = snapshot.data["overdue"]
            let issue = data.flatMap(ExternalServiceState.notice) ?? .unavailable
            if issue == .rateLimited, let retry = data?["retryAfter"]?.intValue, retry > 0 {
                return face.status(.error, L10n.plural("stripe.retry", count: retry, language: language))
            }
            return face.status(.error, issue.message)
        }
        return face.status(.empty, L10n.text("Sandbox\nLast 30 UTC days", id: "stripe.period", language: language))
    }

    @ViewBuilder private func details(_ grant: StripeTileAccess) -> some View {
        if grant == access, let report = grant.report(in: session) {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: L10n.text("Stripe sandbox", id: "stripe.sandbox", language: language)).desktopUIFont(.headline)
                StripeTileSummary(report: report, language: language)
                let linked = StripeTileFocus.destination(binding, client: client) != nil
                if linked {
                    Button(L10n.text("Open overdue invoices for these dates", id: "stripe.open", language: language)) {
                        open(grant, report: report)
                    }.accessibilityIdentifier("stripe-overdue-open")
                }
                if !linked || missingView {
                    Text(verbatim: L10n.text("Enable the invoice view for the same account in Area Settings.", id: "stripe.enable", language: language))
                        .foregroundStyle(DesktopWarning())
                }
                Button(checkLabel) { read(grant) }.accessibilityIdentifier("stripe-overdue-read")
            }
            .privacySensitive()
        }
    }

    @ViewBuilder private func controls(_ grant: StripeTileAccess?, report: StripeTileReport?) -> some View {
        if let grant {
            if report != nil {
                let info = L10n.text("Balances by currency", id: "stripe.currencies", language: language)
                Button { showingDetails.toggle() } label: {
                    Label(info, systemImage: "info.circle").frame(width: 20, height: 24).contentShape(.rect)
                }
                .help(info)
                .desktopPopover(isPresented: $showingDetails) { details(grant) }
            } else if work == nil {
                Button { read(grant) } label: {
                    Label(checkLabel, systemImage: "arrow.clockwise").frame(width: 20, height: 24).contentShape(.rect)
                }
                .help(L10n.text("Check sandbox invoices created in the last 30 UTC days, including today.", id: "stripe.checkPeriod", language: language))
                .accessibilityIdentifier("stripe-overdue-read")
            }
            if work != nil || session.snapshot != nil {
                let hide = work == nil
                    ? L10n.text("Hide", id: "stripe.hide", language: language)
                    : L10n.text("Cancel", id: "stripe.cancel", language: language)
                Button { clear() } label: {
                    Label(hide, systemImage: work == nil ? "eye.slash" : "xmark.circle")
                        .frame(width: 20, height: 24).contentShape(.rect)
                }
                .help(hide)
                .accessibilityIdentifier("stripe-overdue-clear")
            }
        }
    }

    private func navigation(_ grant: StripeTileAccess?, report: StripeTileReport?) -> (() -> Void)? {
        guard let grant, let report, StripeTileFocus.destination(binding, client: client) != nil else { return nil }
        return { open(grant, report: report) }
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        let report = grant?.report(in: session)
        WidgetFace(model: model(grant, report: report), open: navigation(grant, report: report)) {
            controls(grant, report: report)
        }
        .privacySensitive()
        .onScrollVisibilityChange(threshold:0.01) { shown in
            visible = shown
            if !shown { clear() }
        }
        .onChange(of:grant) { clear() }
        .onDisappear { clear(); visible = false }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled, session.deadline == deadline {
                work?.cancel()
                work = nil
                showingDetails = false
                session.expire(at:deadline)
            }
        }
    }
}

/// A count can span currencies, a monetary balance cannot. Preserve exact
/// integer units and all currencies in the separately gated detail popover.
struct StripeWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?
    let language: AppLanguage

    static func safeTitle(_ title: String, base: String, fallback: String) -> String {
        title == base && !base.contains("acct_") ? base : fallback
    }

    func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        .init(title: title, size: size, state: state, message: message,
              presentation: presentation, language: language)
    }

    func result(_ report: StripeTileReport) -> WidgetFaceModel {
        let sandbox = L10n.text("Sandbox", id: "stripe.sandboxShort", language: language)
        let period = "\(report.from) – \(report.to) UTC"
        let warning = L10n.text("Partial results", id: "stripe.incomplete", language: language)
        guard !report.balances.isEmpty else {
            if report.partial { return status(.error, "\(sandbox)\n\(warning)") }
            return status(.empty, L10n.text("Sandbox\nNone overdue in 30 UTC days", id: "stripe.noneOverdue", language: language))
        }
        let total = report.balances.reduce(0) { $0 + $1.count }
        var rows = [WidgetFaceRow(title: L10n.text("Sandbox 30d UTC", id: "stripe.shortPeriod", language: language),
                                  value: L10n.plural("stripe.overdueTotal", count: total, language: language), detail: period)]
        let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
        for item in report.balances.prefix(limit - 1) {
            let unit = L10n.text("\(item.id) minor units", id: "stripe.minorUnits", language: language)
            let count = L10n.plural("stripe.overdue", count: item.count, language: language)
            rows.append(WidgetFaceRow(title: unit, value: String(item.remaining), detail: count))
        }
        return .init(title: title, size: size, rows: rows, message: report.partial ? warning : nil,
                     presentation: presentation, language: language)
    }
}

struct StripeTileSummary: View {
    let report: StripeTileReport
    let language: AppLanguage

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Text(verbatim:"\(report.from) – \(report.to) UTC").desktopUIFont(.caption)
            if report.partial {
                Text(verbatim:L10n.text("Partial results for scanned invoices only. Check a shorter period.", id: "stripe.scanned", language: language))
                    .foregroundStyle(DesktopWarning())
            } else if report.balances.isEmpty {
                Text(verbatim:L10n.text("No overdue invoices created in this period.", id: "stripe.noOverdue", language: language)).foregroundStyle(DesktopSecondary())
            }
            ForEach(report.balances) { row in
                VStack(alignment:.leading,spacing:2) {
                    NativeReportLine {
                        Text(verbatim:row.id)
                        Text(verbatim:L10n.plural("stripe.overdue", count: row.count, language: language))
                    }.desktopUIFont(.headline)
                    Text(verbatim:L10n.plural("stripe.balance", count: row.remaining, language: language))
                        .desktopUIFont(.callout)
                }.monospacedDigit().accessibilityElement(children:.combine)
            }
            let stamp = report.fetched.formatted(.dateTime.year().month().day().hour().minute().second()
                .timeZone().locale(L10n.locale))
            Text(verbatim:L10n.text("Updated \(stamp)", id: "stripe.updated", language: language)).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }.fixedSize(horizontal:false,vertical:true)
    }
}
