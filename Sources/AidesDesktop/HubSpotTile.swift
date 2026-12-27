import AidesCore
import SwiftUI

struct HubSpotTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.hubSpotTileFocus) private var focus
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    @ViewState private var expired = false
    @ViewState private var visible = false
    @ViewState private var unavailable = false
    @ViewState private var session = HubSpotTileSession()

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    private var access: HubSpotTileAccess? {
        guard let workspaceID = workspace.currentWorkspaceID,
              client.catalog?["workspaceID"] == .string(workspaceID.uuidString) else { return nil }
        return HubSpotTileAccess(client,widget:binding,device:workspace.deviceID,connection:workspace.connectionRevision,
                                 online:online,active:active && phase == .active,visible:visible)
    }

    private var copy: ComponentCopy {
        let item = client.installations.first { $0["id"] == binding["installation"] }
        return ComponentCopy(tables:item?["locales"]?.objectValue ?? [:],preferences:client.componentPreferences)
    }

    private func open(_ grant: HubSpotTileAccess) {
        guard grant == access, let focus, focus.stage(grant,client:client,widget:binding), navigate("hubspot") else {
            focus?.keepOnly(nil)
            unavailable = true
            return
        }
        session.clear()
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        let model = Self.widgetFace(title: widgetTitle ?? title, size: size, presentation: presentation,
                                    copy: copy, online: online, active: visible && active && phase == .active,
                                    grant: grant, session: session, expired: expired, unavailable: unavailable)
        WidgetFace(model: model, open: grant.map { current in { open(current) } }) {
            ComponentSourceButton(workspace: workspace, client: client, binding: binding)
        }
        .privacySensitive()
        .onScrollVisibilityChange(threshold:0.01) { shown in
            visible = shown
            if !shown { session.clear() }
        }
        .onDisappear { visible = false; session.clear() }
        .task(id:grant) {
            guard !Task.isCancelled, grant == access else { return }
            expired = false
            unavailable = false
            guard grant != nil else { session.clear(); return }
            await session.load(client,widget:binding,access:{ access })
        }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled, deadline == session.deadline {
                session.expire(at: deadline)
                expired = true
            }
        }
    }

    /// Re-evaluate the grant before projecting anything. Size changes and
    /// display preferences must never start another read or prolong a receipt.
    static func widgetFace(title: String, size: WidgetGridSize, presentation: WidgetPresentation?,
                           copy: ComponentCopy, online: Bool, active: Bool, grant: HubSpotTileAccess?,
                           session: HubSpotTileSession, expired: Bool, unavailable: Bool,
                           now: Date = .now) -> WidgetFaceModel {
        let chinese = copy.controlLanguage == .simplifiedChinese
        func label(_ english: String, _ chineseText: String) -> String { chinese ? chineseText : english }
        func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state,
                            message: message ?? state.caption(chinese: chinese), presentation: presentation)
        }
        guard online else { return status(.offline, ExternalServiceState.offline.message) }
        guard active else { return status(.loading) }
        guard let grant else {
            return status(.denied, label("Check sign-in, portal and task access in Area Settings.",
                                         "请登录并在领域设置中检查门户、视图及任务权限。"))
        }
        if unavailable { return status(.setup, L10n.text("Choose a compatible view in Area Settings.")) }
        guard let receipt = session.current(grant, now: now) else {
            if session.busy { return status(.loading) }
            if let failure = session.failure { return status(.error, failure) }
            if expired || session.deadline.map({ now >= $0 }) == true {
                return status(.expired, label("Count expired. Refresh in HubSpot.", "数量已过期，请在 HubSpot 刷新。"))
            }
            return status(.empty, label("Refresh tasks due in HubSpot.", "请在 HubSpot 刷新到期任务数。"))
        }
        switch receipt.value {
        case let .count(count, partial):
            let value = partial ? label("At least \(count) due", "至少 \(count) 项到期") :
                                  label("\(count) due", "\(count) 项到期")
            let portal = label("Portal #", "门户 #") + grant.portal
            let clock = Date.FormatStyle.dateTime.locale(L10n.locale).hour().minute().second()
            let until = receipt.deadline.formatted(clock)
            let updated = receipt.asOf.formatted(size == .large ? clock.month().day() : clock)
            let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
            let detail = limit < 3 ? label("Hides at \(until)", "\(until) 隐藏") : nil
            let rows = [
                WidgetFaceRow(title: portal, value: value, detail: detail),
                WidgetFaceRow(title: label("Updated", "更新于"), value: updated),
                WidgetFaceRow(title: label("Hidden at", "隐藏于"), value: until)
            ]
            return WidgetFaceModel(title: title, size: size, rows: rows,
                                   message: partial && size != .small ? ExternalServiceState.partial.message : nil,
                                   presentation: presentation)
        case .unknown:
            return status(.error, label("Count unknown. Check task access and refresh in HubSpot.",
                                        "数量未知。请检查任务读取权限并在 HubSpot 刷新。"))
        case .login:
            return status(.setup, copy.message("tile.empty") ?? label("Sign in and refresh tasks due in HubSpot.",
                                                                      "请登录并在 HubSpot 刷新到期任务数。"))
        }
    }
}
