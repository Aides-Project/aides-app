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
        WidgetFace(model: model, open: grant.map { current in { open(current) } })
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
            guard grant != nil,
                  client.widgetValues.publication?.sources[binding.fieldID]?.snapshotAvailable != false
            else { session.clear(); return }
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
        let language = copy.controlLanguage
        func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state, message: message,
                            presentation: presentation, language: language)
        }
        guard online else { return status(.offline, ExternalServiceState.offline.message) }
        guard active else { return status(.loading) }
        guard let grant else {
            return status(.denied, L10n.lookup("hubspot.tile.denied", language: language))
        }
        if unavailable {
            return status(.setup, L10n.text("Choose a compatible view in Area Settings.", language: language))
        }
        guard let receipt = session.current(grant, now: now) else {
            if session.busy { return status(.loading) }
            if let failure = session.failure { return status(.error, failure) }
            if expired || session.deadline.map({ now >= $0 }) == true {
                return status(.expired, L10n.lookup("hubspot.tile.expired", language: language))
            }
            return status(.empty, L10n.lookup("hubspot.tile.empty", language: language))
        }
        switch receipt.value {
        case let .count(count, partial):
            let value = partial
                ? L10n.plural("hubspot.tile.partialDue", count: count, language: language)
                : L10n.plural("hubspot.tile.due", count: count, language: language)
            let portal = L10n.text("Portal #\(grant.portal)", id: "hubspot.tile.portal", language: language)
            let clock = Date.FormatStyle.dateTime.locale(L10n.locale).hour().minute().second()
            let until = receipt.deadline.formatted(clock)
            let updated = receipt.asOf.formatted(size == .large ? clock.month().day() : clock)
            let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
            let detail = limit < 3
                ? L10n.text("Hides at \(until)", id: "hubspot.tile.hidesAt", language: language) : nil
            let rows = [
                WidgetFaceRow(title: portal, value: value, detail: detail),
                WidgetFaceRow(title: L10n.lookup("hubspot.tile.updated", language: language), value: updated),
                WidgetFaceRow(title: L10n.lookup("hubspot.tile.hiddenAt", language: language), value: until)
            ]
            return WidgetFaceModel(title: title, size: size, rows: rows,
                                   message: partial && size != .small ? ExternalServiceState.partial.message : nil,
                                   presentation: presentation, language: language)
        case .unknown:
            return status(.error, L10n.lookup("hubspot.tile.unknown", language: language))
        case .login:
            return status(.setup, copy.message("tile.empty") ?? L10n.lookup("hubspot.tile.login", language: language))
        }
    }
}
