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
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @ViewState private var showingDetails = false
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
        showingDetails = false
        missingView = false
        session.clear()
    }

    private func read(_ grant: XeroTileAccess) {
        guard work == nil, !session.busy, access == grant else { return }
        clear()
        work = Task {
            await session.load(client,binding:binding,validate:XeroTileWeek.validate,scope:{
                access == grant ? grant.lease : nil
            })
            if !Task.isCancelled { work = nil }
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
        let face = XeroTileFace(online: online, foreground: visible && active && phase == .active,
                                grant: grant, session: session)
        let model = face.model(title: widgetTitle ?? title, size: size, presentation: presentation,
                               chinese: chinese, missingView: missingView)
        WidgetFace(model: model, open: openAction(grant, face.week)) {
            if let grant {
                Button {
                    showingDetails = access == grant
                } label: {
                    Label(L10n.text("Source details"), systemImage: "info.circle")
                        .frame(minWidth: 20, minHeight: 20).contentShape(.rect)
                }
                .help(L10n.text("Source details"))
                .accessibilityIdentifier("xero-week-details")
                .desktopPopover(isPresented: $showingDetails) {
                    if access == grant { details(grant) }
                }
                let check = chinese ? "查询本周应付" : "Check this week’s bills"
                let scope = grant.accountLabel + "\n" + (chinese ? "Xero 组织 " : "Xero organisation ") + grant.tenant
                Button { read(grant) } label: {
                    Text(verbatim: chinese ? "查询" : "Check").desktopUIFont(.callout, weight: .medium)
                        .frame(minHeight: 20).contentShape(.rect)
                }
                .disabled(work != nil || session.busy)
                .help(Text(verbatim: check + "\n" + scope))
                .accessibilityLabel(Text(verbatim: check))
                .accessibilityHint(Text(verbatim: scope))
                .accessibilityIdentifier("xero-week-read")
            } else {
                ComponentSourceButton(workspace: workspace, client: client, binding: binding)
            }
        }
        .privacySensitive()
        .onScrollVisibilityChange(threshold:0.01) { shown in
            if !shown { clear() }
            visible = shown
        }
        .onDisappear { clear(); visible = false }
        .onChange(of:grant) { clear() }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            guard !Task.isCancelled, session.deadline == deadline else { return }
            work?.cancel()
            work = nil
            session.expire(at: deadline)
        }
    }

    private func openAction(_ grant: XeroTileAccess?, _ week: XeroTileWeek?) -> (() -> Void)? {
        guard let grant, let week else { return nil }
        return { open(grant, week: week) }
    }

    private func details(_ grant: XeroTileAccess) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: grant.accountLabel).desktopUIFont(.headline)
                ComponentSourceButton(workspace: workspace, client: client, binding: binding)
            }
            Text(verbatim: (chinese ? "Xero 组织 " : "Xero organisation ") + grant.tenant)
                .desktopUIFont(.callout).textSelection(.enabled)
            if let week = grant.week(in: session) {
                XeroTileSummary(week: week, chinese: chinese)
                Button(chinese ? "打开本周应付筛选" : "Open payable filters") { open(grant, week: week) }
                    .buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("xero-week-open")
                if missingView {
                    Text(L10n.text("Choose a compatible view in Area Settings.")).foregroundStyle(DesktopWarning())
                }
            }
        }
        .privacySensitive()
    }
}

/// Rebuild the projection from the current lease on every draw. In particular,
/// an incomplete week may still open its filter, but must never claim zero.
enum XeroTileFace {
    case status(WidgetFaceState, String?)
    case ready(XeroTileAccess, XeroTileWeek?)

    @MainActor
    init(online: Bool, foreground: Bool, grant: XeroTileAccess?, session: ServiceWidgetSession) {
        guard online else { self = .status(.offline, ExternalServiceState.offline.message); return }
        guard foreground else { self = .status(.loading, nil); return }
        guard let grant else { self = .status(.denied, nil); return }
        if session.busy { self = .status(.loading, nil) }
        else if let week = grant.week(in: session) { self = .ready(grant, week) }
        else if let failure = session.failure {
            self = .status(session.deadline == nil ? .expired : .error, failure)
        } else if let snapshot = session.snapshot, session.current(grant.lease) {
            let issue = snapshot.data["week"].flatMap(ExternalServiceState.notice) ?? .unavailable
            self = .status(.error, issue.message)
        } else {
            self = .ready(grant, nil)
        }
    }

    var week: XeroTileWeek? {
        if case .ready(_, let week) = self { week } else { nil }
    }

    @MainActor
    func model(title: String, size: WidgetGridSize, presentation: WidgetPresentation?,
               chinese: Bool, missingView: Bool) -> WidgetFaceModel {
        func status(_ state: WidgetFaceState, _ message: String?) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state,
                            message: message ?? state.caption(chinese: chinese), presentation: presentation)
        }
        switch self {
        case .status(.denied, _):
            return status(.denied, chinese ? "请在领域设置中选择 Xero 组织并允许查询本周应付。" :
                "Choose a Xero organisation and allow bill checks in Area Settings.")
        case let .status(state, message): return status(state, message)
        case let .ready(grant, week):
            let organisation = (chinese ? "组织 …" : "Org …") + String(grant.tenant.suffix(8))
            guard let week else {
                let check = chinese ? "查询本周应付" : "Check this week’s bills"
                return status(.empty, "\(check)\n\(organisation)\n\(grant.accountLabel)")
            }
            let warning = missingView ? L10n.text("Choose a compatible view in Area Settings.") : nil
            guard let count = week.count else {
                let partial = chinese ? "结果不完整，笔数未知。" : "Incomplete results. Count unknown."
                return status(.error, [partial, warning].compactMap { $0 }.joined(separator: "\n"))
            }
            let locale = Locale(identifier: chinese ? "zh-Hans" : "en")
            let dates = "\(week.from) – \(week.to)"
            let stamp = week.fetched.ISO8601Format().replacingOccurrences(of: "T", with: " ")
                .replacingOccurrences(of: "Z", with: " UTC")
            // The compact two-column list omits detail labels. Identify the
            // organisation in its first row even when the card has an alias.
            let compactList = size == .medium && (presentation?.maxRows(for: size) ?? 3) > 1
            let label = chinese ? "到期未清应付" : "Unpaid bills due"
            let rows = [
                WidgetFaceRow(title: compactList ? label + "\n" + organisation : label,
                              value: count.formatted(.number.locale(locale)), detail: compactList ? nil : organisation),
                WidgetFaceRow(title: chinese ? "到期日 UTC" : "Due (UTC)", value: dates),
                WidgetFaceRow(title: chinese ? "更新于" : "Updated", value: stamp),
                WidgetFaceRow(title: chinese ? "账户" : "Account", value: grant.accountLabel)
            ]
            return WidgetFaceModel(title: title, size: size, rows: rows, message: warning, presentation: presentation)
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
