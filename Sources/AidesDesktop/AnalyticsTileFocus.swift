import AidesCore
import SwiftUI

struct AnalyticsTileAccess: Equatable {
    let lease: ServiceWidgetLease
    let source, resource: String
    let days: Int

    @MainActor
    init?(_ client: ComponentClient, widget: ComponentJSON, device: UUID?, connection: Int,
          online: Bool, active: Bool, visible: Bool) {
        let source = widget.text("entry")
        guard widget.text("kind") == "widget", ["ga4", "searchconsole"].contains(source),
              let area = client.area, widget.text("area") == area.uuidString,
              let fields = widget["configuration"], fields.objectValue?.count == 2,
              let resource = fields["resource"]?.stringValue, let days = fields["days"]?.intValue,
              [7, 14, 28].contains(days),
              let lease = ServiceWidgetLease(client, binding: widget, online: online, active: active,
                                             visible: visible, device: device, connection: connection),
              lease.kind == .service, lease.permits("report", input: fields),
              let item = client.members.first(where: { $0["id"] == widget["installation"] }),
              let manifest = item["manifest"], manifest.fieldID == "website-analytics",
              manifest.items("widgets").first(where: { $0.fieldID == source })?.strings("requires") == ["connector:" + source],
              let connector = client.bindings.first(where: { $0["id"] == widget["connector"] }),
              connector.text("entry") == source, connector.items("projects").isEmpty,
              connector["availableOperations"] == nil || connector.strings("availableOperations").contains("report"),
              let definition = item["connectors"]?[source],
              let op = definition.items("operations").first(where: { $0.fieldID == "report" }),
              op.strings("resources") == [source == "ga4" ? "property" : "site"],
              op["execution"]?["profile"]?.fieldID == source,
              let selector = ServiceResourceSelection(connector: definition, entry: source, installation: item.fieldID),
              selector.validID(resource), selector.origin == GroupSourceConsent.google(source)?.origin,
              let account = client.connections.first(where: { $0["id"] == connector["connection"] }),
              selector.accepts(account) else { return nil }
        self.lease = lease
        self.source = source
        self.resource = resource
        self.days = days
    }

    func validate(_ page: ComponentPage) throws {
        guard page.content["presentationVersion"] == .number(4), page.content.text("target") == source,
              page.editor == nil, page.content["state"] == nil, page.content["refresh"] == nil,
              page.content["chat"] == nil, page.content.items("actions").isEmpty,
              page.sources.count == 1, let read = page.sources.first,
              read.fieldID == "report", read.text("operation") == "report",
              read["input"] == .object(["resource": .string("$state.resource"), "days": .string("$state.days")])
        else { throw ComponentPage.Invalid.unsupported }
    }

    @MainActor
    func report(in session: ServiceWidgetSession) -> AnalyticsTileReport? {
        guard session.current(lease), let snapshot = session.snapshot, snapshot.failures.isEmpty,
              snapshot.fields == .object(["resource": .string(resource), "days": .number(Double(days))]),
              let data = snapshot.data["report"] else { return nil }
        return AnalyticsTileReport(data, source: source, resource: resource, days: days)
    }
}

@MainActor
final class AnalyticsTileFocus {
    private struct Route {
        let access: AnalyticsTileAccess
        let view: ComponentJSON
        let widgetID, end: String
        let deadline: Date
    }
    private var pending: Route?

    /// Claim malformed cards too. They must not fall through to auto-refresh.
    static func applies(_ widget: ComponentJSON, client: ComponentClient) -> Bool {
        guard widget.text("kind") == "widget" else { return false }
        return client.installations.contains {
            $0["id"] == widget["installation"] && $0["manifest"]?.fieldID == "website-analytics"
        } || client.bindings.contains {
            $0["id"] == widget["connector"] && ["ga4", "searchconsole"].contains($0.text("entry"))
        }
    }

    private func destination(_ widget: ComponentJSON, access: AnalyticsTileAccess,
                             client: ComponentClient) -> ComponentJSON? {
        let source = access.source
        guard access.lease.matches(client, widget: widget), (try? client.visibleWidget(matching: widget)) != nil,
              let target = client.pageDestination(source, from: widget),
              let view = client.pages("view").first(where: { $0.fieldID == target }),
              view["connectorVersion"] == widget["connectorVersion"], view["version"]?.intValue != nil,
              view["expires"].map({ Double($0.intValue ?? 0) > Date.now.timeIntervalSince1970 }) != false,
              view["configuration"] == nil || view["configuration"] == .object([:]),
              let item = client.members.first(where: { $0["id"] == view["installation"] }),
              let entry = item["manifest"]?.items("views").first(where: { $0.fieldID == source }),
              entry.strings("requires") == ["connector:" + source],
              let op = item["connectors"]?[source]?.items("operations").first(where: { $0.fieldID == "report" }),
              op.strings("availability").contains("view") else { return nil }
        return view
    }

    func stage(_ widget: ComponentJSON, session: ServiceWidgetSession, access: AnalyticsTileAccess,
               client: ComponentClient) -> Bool {
        pending = nil
        guard let report = access.report(in: session), let deadline = session.deadline,
              let view = destination(widget, access: access, client: client) else { return false }
        pending = Route(access: access, view: view, widgetID: widget.fieldID, end: report.current.end, deadline: deadline)
        return true
    }

    func keepOnly(_ selection: WorkspacePage?) {
        if let pending, selection != .component(pending.view.fieldID) { self.pending = nil }
    }

    /// The source card has unmounted. Recheck its grant and the selected view
    /// on delivery. Only transfer filters, never the report or a read request.
    func take(view: ComponentJSON, client: ComponentClient, device: UUID?, connection: Int, online: Bool,
              now: Date = .now) -> ComponentJSON? {
        defer { pending = nil }
        guard let route = pending, now < route.deadline, view == route.view,
              let widget = client.pages("widget").first(where: { $0.fieldID == route.widgetID }),
              let access = AnalyticsTileAccess(client, widget: widget, device: device, connection: connection,
                                               online: online, active: true, visible: true),
              access == route.access, destination(widget, access: access, client: client) == view else { return nil }
        let fields = ComponentJSON.object(["resource": .string(access.resource), "days": .string(String(access.days)),
                                           "endDate": .string(route.end), "page": .string("1"), "listPage": .string("1")])
        return access.source == "ga4" ? fields.updating("traffic", .string("organic")) : fields.updating("keyword", .string(""))
    }
}

extension EnvironmentValues {
    @Entry var analyticsTileFocus: AnalyticsTileFocus? = nil
}
