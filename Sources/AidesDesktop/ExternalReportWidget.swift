import AidesCore
import SwiftUI

/// These reports require a fresh external provider query. Their component
/// pages own that action. The card can only open a unique, currently granted
/// view of the same connector. It never starts the query or stages a filter.
struct ExternalReportWidget: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let target: String
    let navigate: (String) -> Bool
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation

    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    @ViewState private var visible = false
    @ViewState private var validated: UUID?

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    @MainActor static func destination(_ binding: ComponentJSON, target: String,
                                       client: ComponentClient) -> String? {
        guard ["stripe", "xero", "shopify", "sentry", "ga4", "searchconsole"].contains(target),
              binding.text("kind") == "widget", let connector = binding["connector"],
              let source = client.bindings.first(where: { $0["id"] == connector }),
              source.flag("enabled"), source.text("entry") == target,
              source["version"] == binding["connectorVersion"],
              let id = client.pageDestination(target, from: binding),
              let page = client.pages("view").first(where: { $0.fieldID == id }),
              page["connector"] == connector, page["installation"] == binding["installation"],
              page["connectorVersion"] == source["version"], !client.pagePresentation(page).needsReview
        else { return nil }
        return id
    }

    var body: some View {
        let id = online ? Self.destination(binding, target: target, client: client) : nil
        let open: (() -> Void)? = id.map { expected in
            return {
                guard online, expected == Self.destination(binding, target: target, client: client) else { return }
                _ = navigate(target)
            }
        }
        let name = widgetTitle ?? title
        let current = report
        let model = current.flatMap { validated == $0.id ? face($0, name: name) : nil }
        WidgetFace(model: model ?? WidgetFaceModel(title: name, size: size,
            state: !online ? .offline : id == nil ? .setup : .empty,
            message: id == nil ? nil : L10n.text("Open view"), presentation: presentation), open: open)
            .privacySensitive()
            .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
            .onDisappear { visible = false; validated = nil }
            .task(id: current?.id) {
                validated = nil
                guard let current, !Task.isCancelled else { return }
                // Load only the local page declaration. An operation invocation
                // would repeat the query or inadvertently widen its scope.
                do {
                    let response = try await client.pageRequest("page", binding: binding)
                    let item = client.installations.first { $0["id"] == binding["installation"] }
                    let page = try ComponentPage(response["page"] ?? .null,
                        assets: response["assets"]?.objectValue ?? [:], tables: item?["locales"]?.objectValue ?? [:],
                        preferences: client.componentPreferences)
                    try current.grant.validate(page)
                    guard !Task.isCancelled, current.id == report?.id else { return }
                    validated = current.id
                } catch { return }
            }
    }

    private var report: NativeWidgetReport? {
        guard visible, online, active, phase == .active,
              let value = client.widgetValues.reports[binding.fieldID],
              value.current(client, widget: binding, host: client.mediaHost?()) else { return nil }
        return value
    }

    private func face(_ report: NativeWidgetReport, name: String) -> WidgetFaceModel? {
        let item = client.installations.first { $0["id"] == binding["installation"] }
        let language = ComponentCopy(tables: item?["locales"]?.objectValue ?? [:],
                                     preferences: client.componentPreferences).controlLanguage
        switch (report.grant, report.value) {
        case (.xero(let grant), .week(let value)):
            return XeroTileFace.ready(grant, value).model(title: name, size: size, presentation: presentation,
                                                          language: language, missingView: false)
        case (.stripe, .overdue(let value)):
            return StripeWidgetFace(title: name, size: size, presentation: presentation, language: language).result(value)
        case (.analytics(let grant), .analytics(let value)):
            return AnalyticsWidgetFace(title: name, size: size, presentation: presentation, language: language)
                .result(value, source: grant.source, resource: grant.resource, missingView: false)
        case (.sentry(let grant), .trend(let value)):
            return SentryTile.widgetFace(title: name, size: size, presentation: presentation, language: language,
                                         online: true, active: true, grant: grant, result: .received(value))
        case (.shop(let grant), .stock(let date, let count, let partial)):
            let threshold = grant.filter.threshold.formatted(.number.locale(L10n.locale))
            let scope = L10n.text("Page 1, available < \(threshold)", id: "shop.firstPageFiltered", language: language)
            let measured = count == 0 ? L10n.lookup("shop.noMeasuredMatchesFirstPage", language: language)
                : L10n.plural("shop.lowCount", count: count, language: language)
            let stamp = date.formatted(.dateTime.locale(L10n.locale).month().day().hour().minute())
            return WidgetFaceModel(title: name, size: size, rows: [.init(title: scope, value: measured, detail: stamp)],
                message: partial ? L10n.lookup("shop.partial", language: language) : nil,
                presentation: presentation, language: language)
        default: return nil
        }
    }
}
