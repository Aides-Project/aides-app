import AidesCore
import SwiftUI

/// A manual foreground read. Mounting, scrolling, reconnecting and opening the
/// invoice form are never triggers for a provider request.
struct XeroTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.xeroTileFocus) private var focus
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

    private var access: XeroTileAccess? {
        if let id = workspace.currentWorkspaceID, client.catalog?["workspaceID"] != .string(id.uuidString) { return nil }
        return XeroTileAccess(client,widget:binding,device:workspace.deviceID,connection:workspace.connectionRevision,
                              online:online,active:active && phase == .active,visible:visible)
    }

    private var chinese: Bool {
        let order = ComponentCopy.order(client.componentPreferences ?? ComponentCopy.preferred)
        return order.first(where:{ $0 == "en" || $0 == "zh-Hans" }) == "zh-Hans"
    }

    private func clear() {
        work?.cancel()
        work = nil
        missingView = false
        session.clear()
    }

    private func read(_ grant: XeroTileAccess) {
        guard !session.busy, access == grant else { return }
        clear()
        work = Task {
            await session.load(client,binding:binding,validate:XeroTileWeek.validate,scope:{
                access == grant ? grant.lease : nil
            })
        }
    }

    private func open(_ grant: XeroTileAccess, week: XeroTileWeek) {
        guard access == grant, grant.week(in:session) == week, let focus,
              focus.stage(binding,session:session,access:grant,client:client), navigate("xero") else {
            focus?.keepOnly(nil)
            missingView = true
            return
        }
        clear()
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(verbatim:title).desktopUIFont(.title3,weight:.semibold)
                    .frame(maxWidth:.infinity,alignment:.leading)
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
            if !online {
                Text(ExternalServiceState.offline.message).foregroundStyle(DesktopSecondary())
            } else if let grant {
                Text(verbatim:grant.accountLabel).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                let tenant = String(grant.tenant.suffix(8))
                Text(verbatim:chinese ? "Xero 组织 …\(tenant)" : "Xero organisation …\(tenant)")
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .accessibilityLabel(Text(verbatim:(chinese ? "Xero 组织 " : "Xero organisation ") + grant.tenant))
                    .help(grant.tenant)
                if session.busy {
                    ProgressView().controlSize(.small).accessibilityLabel(Text(verbatim:chinese ? "读取本周应付" : "Checking bills"))
                } else {
                    if let week = grant.week(in:session) {
                        XeroTileSummary(week:week,chinese:chinese)
                        Button(chinese ? "打开本周应付筛选" : "Open payable filters") { open(grant,week:week) }
                            .accessibilityIdentifier("xero-week-open")
                        if missingView {
                            Text(L10n.text("Choose a compatible view in Area Settings.")).foregroundStyle(DesktopWarning())
                        }
                    } else if let failure = session.failure {
                        Text(verbatim:failure).foregroundStyle(DesktopWarning())
                    } else if session.current(grant.lease), let snapshot = session.snapshot {
                        let issue = snapshot.data["week"].flatMap(ExternalServiceState.notice) ?? .unavailable
                        Text(verbatim:issue.message).foregroundStyle(DesktopWarning())
                    }
                    Button(chinese ? "查询本周应付" : "Check this week’s bills") { read(grant) }
                        .accessibilityIdentifier("xero-week-read")
                }
            } else if visible && active && phase == .active {
                Text(verbatim:chinese ? "请在领域设置中选择已授权的 Xero 组织，并允许查询本周应付。" :
                    "In Area Settings, choose a connected Xero organisation and allow this week’s bills.")
                    .foregroundStyle(DesktopSecondary())
            }
        }
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
        .onScrollVisibilityChange(threshold:0.01) { shown in
            if !shown { clear() }
            visible = shown
        }
        .onDisappear { clear() }
        .onChange(of:grant) { clear() }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled { session.expire(at:deadline) }
        }
    }
}

struct XeroTileSummary: View {
    let week: XeroTileWeek
    let chinese: Bool

    var body: some View {
        let locale = Locale(identifier:chinese ? "zh-Hans" : "en")
        VStack(alignment:.leading,spacing:4) {
            Text(verbatim:chinese ? "到期未清的应付账单" : "Outstanding bills due").desktopUIFont(.callout)
            Text(verbatim:"\(week.from) – \(week.to) UTC").desktopUIFont(.caption)
            if let count = week.count {
                Text(verbatim:count.formatted(.number.locale(locale)))
                    .desktopUIFont(.largeTitle,weight:.semibold).monospacedDigit()
            } else {
                Text(verbatim:chinese ? "结果不完整，笔数未知。" : "Incomplete results. Count unknown.")
                    .foregroundStyle(DesktopWarning())
            }
            let stamp = week.fetched.formatted(.dateTime.year().month().day().hour().minute().second()
                .timeZone().locale(locale))
            Text(verbatim:(chinese ? "更新于 " : "Updated ") + stamp).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        .fixedSize(horizontal:false,vertical:true)
        .accessibilityElement(children:.combine)
    }
}
