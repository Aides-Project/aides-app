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
    @Environment(\.stripeTileFocus) private var focus
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @ViewState private var visible = false
    @ViewState private var session = ServiceWidgetSession()
    @ViewState private var work: Task<Void,Never>?
    @ViewState private var missingView = false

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
            return
        }
        clear()
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        let report = grant?.report(in:session)
        let linked = report != nil && StripeTileFocus.destination(binding,client:client) != nil
        VStack(alignment:.leading,spacing:10) {
            // Duplicate destination titles can include an account or a resource.
            // Only use the local nickname or the package's label on this card.
            let name = binding["widgetLayout"]?.text("name").trimmed ?? ""
            let base = name.isEmpty ? client.entryTitle(binding) : name
            let safeTitle = title == base && !base.contains("acct_") ? title :
                copy.message("widget.overdue.name") ?? label("Stripe overdue invoices","Stripe 逾期发票")
            Text(verbatim:safeTitle).desktopUIFont(.title3,weight:.semibold)
            if !online {
                Text(ExternalServiceState.offline.message).foregroundStyle(DesktopSecondary())
            } else if let grant {
                Text(label("Stripe sandbox", "Stripe 沙箱")).desktopUIFont(.callout)
                if report == nil {
                    Text(label("Created in the last 30 UTC days, including today", "最近 30 天内创建，按 UTC 计算，含今天"))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
                if let report {
                    StripeTileSummary(report:report,chinese:copy.controlLanguage == .simplifiedChinese)
                    if linked {
                        Button(label("Open overdue invoices for these dates","打开同一期间的逾期发票")) {
                            open(grant,report:report)
                        }.buttonStyle(.desktopFlat).accessibilityIdentifier("stripe-overdue-open")
                    }
                    if missingView || !linked {
                        Text(verbatim:label("Enable the invoice view for the same account in Area Settings.",
                                            "请在领域设置中为同一账号启用发票详情和读取权限。"))
                            .foregroundStyle(DesktopWarning())
                    }
                } else if let failure = session.failure {
                    Text(verbatim:failure).foregroundStyle(DesktopWarning())
                } else if session.current(grant.lease), let snapshot = session.snapshot {
                    let data = snapshot.data["overdue"]
                    let issue = data.flatMap(ExternalServiceState.notice) ?? .unavailable
                    Text(verbatim:issue.message).foregroundStyle(DesktopWarning())
                    if issue == .rateLimited, let retry = data?["retryAfter"]?.intValue, retry > 0 {
                        Text(verbatim:label("Retry after \(retry) seconds.","请在 \(retry) 秒后重试。")).desktopUIFont(.caption)
                    }
                }
                NativeReportLine {
                    if work == nil {
                        Button(copy.message("tile.check") ?? label("Check overdue invoices","查询逾期发票")) { read(grant) }
                            .accessibilityIdentifier("stripe-overdue-read")
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    if work != nil || session.snapshot != nil {
                        Button(work == nil ? label("Hide","隐藏") : label("Cancel","取消")) { clear() }
                            .accessibilityIdentifier("stripe-overdue-clear")
                    }
                }.buttonStyle(.desktopFlat)
            } else if visible && active && phase == .active {
                Text(verbatim:label("Check the sandbox account and overdue invoice access in Area Settings.",
                                    "请在领域设置中检查沙箱账号及逾期发票读取权限。")).foregroundStyle(DesktopSecondary())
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
        .onDisappear { clear(); visible = false }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled, session.deadline == deadline {
                work?.cancel()
                work = nil
                session.expire(at:deadline)
            }
        }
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
