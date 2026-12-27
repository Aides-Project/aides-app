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

    private func label(_ en: String, _ zh: String) -> String {
        copy.controlLanguage == .simplifiedChinese ? zh : en
    }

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

    private var checkLabel: String { copy.message("tile.check") ?? label("Check overdue invoices", "查询逾期发票") }

    private func model(_ grant: StripeTileAccess?, report: StripeTileReport?) -> WidgetFaceModel {
        // The dashboard may disambiguate duplicate titles with private account
        // identifiers. Only accept the local nickname or the package label.
        let name = binding["widgetLayout"]?.text("name").trimmed ?? ""
        let base = name.isEmpty ? client.entryTitle(binding) : name
        let face = StripeWidgetFace(title: StripeWidgetFace.safeTitle(dashboardTitle ?? title, base: base,
            fallback: copy.message("widget.overdue.name") ?? label("Stripe overdue invoices", "Stripe 逾期发票")),
            size: size, presentation: presentation, chinese: copy.controlLanguage == .simplifiedChinese)
        guard online else { return face.status(.offline, ExternalServiceState.offline.message) }
        guard visible && active && phase == .active else { return face.status(.loading) }
        guard let grant else {
            return face.status(.denied, label("Check sandbox access in Area Settings.", "请在领域设置中检查沙箱读取权限。"))
        }
        if let report { return face.result(report) }
        if work != nil { return face.status(.loading, label("Checking invoices…", "正在查询发票…")) }
        if let failure = session.failure { return face.status(.error, failure) }
        if session.current(grant.lease), let snapshot = session.snapshot {
            let data = snapshot.data["overdue"]
            let issue = data.flatMap(ExternalServiceState.notice) ?? .unavailable
            if issue == .rateLimited, let retry = data?["retryAfter"]?.intValue, retry > 0 {
                return face.status(.error, label("Retry after \(retry) seconds.", "请在 \(retry) 秒后重试。"))
            }
            return face.status(.error, issue.message)
        }
        return face.status(.empty, label("Sandbox\nLast 30 UTC days", "沙箱\n最近 30 天（UTC）"))
    }

    @ViewBuilder private func details(_ grant: StripeTileAccess) -> some View {
        if grant == access, let report = grant.report(in: session) {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: label("Stripe sandbox", "Stripe 沙箱")).desktopUIFont(.headline)
                StripeTileSummary(report: report, chinese: copy.controlLanguage == .simplifiedChinese)
                let linked = StripeTileFocus.destination(binding, client: client) != nil
                if linked {
                    Button(label("Open overdue invoices for these dates", "打开同一期间的逾期发票")) {
                        open(grant, report: report)
                    }.accessibilityIdentifier("stripe-overdue-open")
                }
                if !linked || missingView {
                    Text(verbatim: label("Enable the invoice view for the same account in Area Settings.",
                                         "请在领域设置中为同一账号启用发票详情和读取权限。"))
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
                let info = label("Balances by currency", "分币种查看余额")
                Button { showingDetails.toggle() } label: {
                    Label(info, systemImage: "info.circle").frame(width: 20, height: 24).contentShape(.rect)
                }
                .help(info)
                .desktopPopover(isPresented: $showingDetails) { details(grant) }
            } else if work == nil {
                Button { read(grant) } label: {
                    Label(checkLabel, systemImage: "arrow.clockwise").frame(width: 20, height: 24).contentShape(.rect)
                }
                .help(label("Check sandbox invoices created in the last 30 UTC days, including today.",
                            "查询最近 30 天内创建的沙箱发票，按 UTC 计算，含今天。"))
                .accessibilityIdentifier("stripe-overdue-read")
            }
            if work != nil || session.snapshot != nil {
                let hide = work == nil ? label("Hide", "隐藏") : label("Cancel", "取消")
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
    let chinese: Bool

    static func safeTitle(_ title: String, base: String, fallback: String) -> String {
        title == base && !base.contains("acct_") ? base : fallback
    }

    func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        .init(title: title, size: size, state: state, message: message ?? state.caption(chinese: chinese),
              presentation: presentation)
    }

    func result(_ report: StripeTileReport) -> WidgetFaceModel {
        let sandbox = chinese ? "沙箱" : "Sandbox"
        let period = "\(report.from) – \(report.to) UTC"
        let warning = chinese ? "结果不完整" : "Partial results"
        guard !report.balances.isEmpty else {
            if report.partial { return status(.error, "\(sandbox)\n\(warning)") }
            return status(.empty, chinese ? "沙箱近 30 天无逾期发票（UTC）" : "Sandbox\nNone overdue in 30 UTC days")
        }
        let total = report.balances.reduce(0) { $0 + $1.count }
        var rows = [WidgetFaceRow(title: chinese ? "沙箱近 30 天（UTC）" : "Sandbox 30d UTC",
                                  value: chinese ? "逾期 \(total) 笔" : "\(total) overdue", detail: period)]
        let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
        for item in report.balances.prefix(limit - 1) {
            let unit = chinese ? "\(item.id) 最小货币单位" : "\(item.id) minor units"
            let count = chinese ? "逾期 \(item.count) 笔" : "Overdue \(item.count)"
            rows.append(WidgetFaceRow(title: unit, value: String(item.remaining), detail: count))
        }
        return .init(title: title, size: size, rows: rows, message: report.partial ? warning : nil,
                     presentation: presentation)
    }
}

struct StripeTileSummary: View {
    let report: StripeTileReport
    let chinese: Bool

    var body: some View {
        let locale = Locale(identifier:chinese ? "zh-Hans" : "en")
        VStack(alignment:.leading,spacing:6) {
            Text(verbatim:"\(report.from) – \(report.to) UTC").desktopUIFont(.caption)
            if report.partial {
                Text(verbatim:chinese ? "仅统计已检查的发票，结果不完整。请缩短查询时段。" :
                    "Partial results for scanned invoices only. Check a shorter period.")
                    .foregroundStyle(DesktopWarning())
            } else if report.balances.isEmpty {
                Text(verbatim:chinese ? "此期间创建的发票中没有逾期项。" :
                    "No overdue invoices created in this period.").foregroundStyle(DesktopSecondary())
            }
            ForEach(report.balances) { row in
                let count = row.count.formatted(.number.locale(locale))
                let balance = row.remaining.formatted(.number.locale(locale))
                VStack(alignment:.leading,spacing:2) {
                    NativeReportLine {
                        Text(verbatim:row.id)
                        Text(verbatim:chinese ? "逾期 \(count) 笔" : "Overdue \(count)")
                    }.desktopUIFont(.headline)
                    Text(verbatim:chinese ? "未付余额 \(balance)（最小货币单位）" : "Balance \(balance) minor units")
                        .desktopUIFont(.callout)
                }.monospacedDigit().accessibilityElement(children:.combine)
            }
            let stamp = report.fetched.formatted(.dateTime.year().month().day().hour().minute().second()
                .timeZone().locale(locale))
            Text(verbatim:(chinese ? "更新于 " : "Updated ") + stamp).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }.fixedSize(horizontal:false,vertical:true)
    }
}
