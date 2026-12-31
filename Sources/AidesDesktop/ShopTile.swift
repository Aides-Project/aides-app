import AidesCore
import SwiftUI

/// A manual, foreground projection. The generic service panel's mount and
/// refresh timer must never initiate a Shopify inventory read.
struct ShopTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.dashboardWidgetSize) private var widgetSize
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.shopTileFocus) private var focus
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @ViewState private var session = ServiceWidgetSession()
    @ViewState private var visible = false
    @ViewState private var unavailable = false
    @ViewState private var showingDetails = false
    @ViewState private var request: Request?

    private struct Request: Equatable {
        let access: ShopTileAccess
        let id = UUID()
    }

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    private var access: ShopTileAccess? {
        guard let workspaceID = workspace.currentWorkspaceID,
              client.catalog?["workspaceID"] == .string(workspaceID.uuidString) else { return nil }
        return ShopTileAccess(client,widget:binding,device:workspace.deviceID,connection:workspace.connectionRevision,
                              online:online,active:active && phase == .active,visible:visible)
    }

    private var copy: ComponentCopy {
        let item = client.installations.first { $0["id"] == binding["installation"] }
        return ComponentCopy(tables:item?["locales"]?.objectValue ?? [:],preferences:client.componentPreferences)
    }

    private var language: AppLanguage { copy.controlLanguage }

    private func clear() {
        request = nil
        showingDetails = false
        session.clear()
        unavailable = false
    }

    private func open(_ grant: ShopTileAccess) {
        guard grant == access, let focus, focus.stage(binding,access:grant,client:client), navigate("shopify") else {
            focus?.keepOnly(nil)
            unavailable = true
            showingDetails = grant == access
            return
        }
        clear()
    }

    private func check(_ grant: ShopTileAccess) {
        guard request == nil, !session.busy, grant == access else { return }
        clear()
        request = Request(access:grant)
    }

    private func openAction(_ grant: ShopTileAccess?) -> (() -> Void)? {
        guard let grant, client.pageDestination("shopify",from:binding) != nil else { return nil }
        return { open(grant) }
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        let face = ShopWidgetFace(title:widgetTitle ?? title, size:widgetSize, presentation:presentation,
                                  language: language)
        let model = face.model(online:online, foreground:visible && active && phase == .active,
                               configured:ShopTileFilter(binding["configuration"]) != nil,
                               grant:grant, session:session, checking:request != nil)
        WidgetFace(model:model, open:openAction(grant)) {
            if let grant {
                controls(grant)
            } else {
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
        }
        .privacySensitive()
        .onScrollVisibilityChange(threshold:0.01) { shown in
            visible = shown
            if !shown { clear() }
        }
        .onChange(of:grant) { clear() }
        .onDisappear { visible = false; clear() }
        .task(id:request) {
            guard let request, request.access == access, !Task.isCancelled else { return }
            await session.load(client,binding:binding,validate:request.access.filter.validate,
                               scope:{ access == request.access ? request.access.lease : nil })
            if request == self.request { self.request = nil }
        }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            guard !Task.isCancelled, session.deadline == deadline else { return }
            showingDetails = false
            request = nil
            session.expire(at:deadline)
        }
    }

    private var checkLabel: String {
        copy.message("tile.check") ?? L10n.lookup("shop.checkFirstPage", language: language)
    }

    @ViewBuilder private func controls(_ grant: ShopTileAccess) -> some View {
        let info = L10n.lookup("shop.details", language: language)
        Button { showingDetails = access == grant } label: {
            Label(info,systemImage:"info.circle").frame(width:20,height:24).contentShape(.rect)
        }
        .help(info)
        .accessibilityIdentifier("shopify-tile-details")
        .desktopPopover(isPresented:$showingDetails) {
            if grant == access { details(grant) }
        }
        let checking = request != nil || session.busy
        if checking || (session.current(grant.lease) && session.snapshot != nil) {
            let hide = checking ? L10n.text("Cancel", language: language)
                                : L10n.lookup("shop.hide", language: language)
            Button { clear() } label: {
                Label(hide,systemImage:checking ? "xmark.circle" : "eye.slash")
                    .frame(width:20,height:24).contentShape(.rect)
            }
            .help(hide)
            .accessibilityIdentifier("shopify-tile-clear")
        } else {
            let filter = grant.filter
            let threshold = filter.threshold.formatted(.number.locale(L10n.locale))
            let scope = [grant.accountLabel, filter.shop,
                         L10n.text("Location #\(filter.location)", id: "shop.locationNumber", language: language),
                         L10n.text("Available < \(threshold)", id: "shop.availability", language: language)]
                .joined(separator: "\n")
            Button { check(grant) } label: {
                Text(verbatim:L10n.lookup("shop.check", language: language)).desktopUIFont(.callout,weight:.medium)
                    .frame(minHeight:24).contentShape(.rect)
            }
            .help(Text(verbatim:checkLabel + "\n" + scope))
            .accessibilityLabel(Text(verbatim:checkLabel))
            .accessibilityHint(Text(verbatim:scope))
            .accessibilityIdentifier("shopify-tile-read")
        }
    }

    private func details(_ grant: ShopTileAccess) -> some View {
        let filter = grant.filter
        let threshold = filter.threshold.formatted(.number.locale(L10n.locale))
        return VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(verbatim:filter.shop).desktopUIFont(.headline)
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
            Text(verbatim:grant.accountLabel)
            NativeReportLine {
                Text(L10n.text("Location #\(filter.location)", id: "shop.locationNumber", language: language))
                Text(L10n.text("Available < \(threshold)", id: "shop.availability", language: language))
            }.desktopUIFont(.callout).monospacedDigit()
            NativeReportLine {
                Button(checkLabel) { check(grant) }.disabled(request != nil || session.busy)
                if let action = openAction(grant) {
                    Button(L10n.lookup("shop.openFilter", language: language),action:action)
                        .accessibilityIdentifier("shopify-tile-open")
                }
            }
            if unavailable || client.pageDestination("shopify",from:binding) == nil {
                Text(L10n.text("Choose a compatible view in Area Settings.", language: language))
                    .foregroundStyle(DesktopSecondary())
            }
            if session.current(grant.lease), let snapshot = session.snapshot, snapshot.failures.isEmpty,
               let data = snapshot.data["low"], let stock = ShopTileStock(data,filter:filter) {
                rows(stock)
            }
        }.privacySensitive()
    }

    @ViewBuilder private func rows(_ stock: ShopTileStock) -> some View {
        let time = stock.asOf.formatted(.dateTime.locale(L10n.locale).month().day().hour().minute())
        Text(verbatim:stock.warehouse).desktopUIFont(.headline)
        NativeReportLine {
            Text(L10n.text("Updated \(time)", id: "shop.updated", language: language))
            Text(L10n.plural("shop.checked", count: stock.checked, language: language))
        }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        if stock.unknown > 0 || stock.untracked > 0 {
            NativeReportLine {
                if stock.unknown > 0 { Text(L10n.plural("shop.missing", count: stock.unknown, language: language)) }
                if stock.untracked > 0 { Text(L10n.plural("shop.untracked", count: stock.untracked, language: language)) }
            }.desktopUIFont(.caption).foregroundStyle(DesktopWarning())
        }
        if stock.variants.isEmpty {
            Text(L10n.lookup("shop.noMeasuredMatches", language: language)).foregroundStyle(DesktopSecondary())
        }
        ForEach(stock.variants) { row in
            VStack(alignment:.leading,spacing:2) {
                Text(verbatim:row.title).lineLimit(2)
                NativeReportLine {
                    Text(L10n.plural("shop.availableUnits", count: row.available, language: language))
                    Text(verbatim:"#\(row.id)")
                }.monospacedDigit().foregroundStyle(DesktopSecondary()).desktopUIFont(.caption)
            }
            .accessibilityElement(children:.combine)
        }
        if stock.hasMore {
            Text(L10n.lookup("shop.partialResults", language: language))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
    }
}

/// Only a currently granted, explicitly fetched first page can supply rows.
/// Keep the page boundary visible even when the title is a user-defined alias.
@MainActor
struct ShopWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?
    let language: AppLanguage

    private func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        .init(title:title, size:size, state:state,
              message:message, presentation:presentation, language: language)
    }

    func model(online: Bool, foreground: Bool, configured: Bool, grant: ShopTileAccess?,
               session: ServiceWidgetSession, checking: Bool) -> WidgetFaceModel {
        guard online else { return status(.offline, ExternalServiceState.offline.message) }
        guard foreground else { return status(.loading) }
        guard configured else {
            return status(.setup, L10n.lookup("shop.setup", language: language))
        }
        guard let grant else {
            return status(.denied, L10n.lookup("shop.access", language: language))
        }
        guard !checking, !session.busy else { return status(.loading) }
        if let failure = session.failure {
            return status(session.deadline == nil ? .expired : .error, failure)
        }
        let filter = grant.filter
        guard let snapshot = session.snapshot else {
            let threshold = filter.threshold.formatted(.number.locale(L10n.locale))
            let scope = L10n.text("Page 1, available < \(threshold)", id: "shop.firstPageFilter", language: language)
            return status(.empty, "\(scope)\n\(filter.shop)\n#\(filter.location)")
        }
        guard session.current(grant.lease) else { return status(.expired) }
        guard snapshot.failures.isEmpty, let data = snapshot.data["low"] else {
            return status(.error, snapshot.failures.first ?? ExternalServiceState.unavailable.message)
        }
        return result(data, filter:filter)
    }

    func result(_ data: ComponentJSON, filter: ShopTileFilter) -> WidgetFaceModel {
        guard let stock = ShopTileStock(data,filter:filter) else {
            if let issue = ExternalServiceState.notice(data), [.offline,.rateLimited].contains(issue) {
                return status(issue == .offline ? .offline : .error, issue.message)
            }
            return status(.error, ExternalServiceState.unavailable.message)
        }
        let partial = stock.hasMore || stock.unknown > 0 || stock.untracked > 0
        let warning = L10n.lookup("shop.partial", language: language)
        guard !stock.variants.isEmpty else {
            let empty = L10n.lookup("shop.noMeasuredMatchesFirstPage", language: language)
            return status(.empty, partial ? warning + "\n" + empty : empty)
        }
        let threshold = filter.threshold.formatted(.number.locale(L10n.locale))
        let scope = L10n.text("Page 1, available < \(threshold)", id: "shop.firstPageFiltered", language: language)
        let count = stock.variants.count
        let total = L10n.plural("shop.lowCount", count: count, language: language)
        let time = stock.asOf.formatted(.dateTime.locale(L10n.locale).month().day().hour().minute())
        let detail = L10n.text("\(stock.warehouse), \(time)", id: "shop.asOf", language: language)
        var rows = [WidgetFaceRow(title: scope, value: total, detail: detail)]
        let limit = presentation?.maxRows(for:size) ?? WidgetPresentation.rowLimit(for:size)
        for row in stock.variants.prefix(limit - 1) {
            rows.append(WidgetFaceRow(title:row.title,value:L10n.plural("shop.units", count: row.available, language: language),
                                      detail:"#\(row.id)"))
        }
        return .init(title: title, size: size, rows: rows, message: partial ? warning : nil,
                     presentation: presentation, language: language)
    }
}
