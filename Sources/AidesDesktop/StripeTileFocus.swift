import AidesCore
import SwiftUI

/// The API returns no identity with an aggregate. Tie its lifetime to the
/// exact selected account and lease. The private subject stays on the host.
struct StripeTileAccess: Equatable {
    let lease: ServiceWidgetLease
    let resource: String

    @MainActor
    init?(_ client: ComponentClient, widget: ComponentJSON, device: UUID?, connection: Int,
          online: Bool, active: Bool, visible: Bool) {
        guard widget.text("kind") == "widget", widget.text("entry") == "overdue",
              let area = client.area, widget.text("area") == area.uuidString,
              let fields = widget["configuration"], fields.objectValue?.count == 1,
              let resource = fields["resource"]?.stringValue, resource.wholeMatch(of:/acct_[A-Za-z0-9]{1,128}/) != nil,
              let lease = ServiceWidgetLease(client,binding:widget,online:online,active:active,
                                             visible:visible,device:device,connection:connection),
              lease.kind == .service, lease.permits("overdue",input:fields),
              let item = client.members.first(where:{ $0["id"] == widget["installation"] }),
              let manifest = item["manifest"], manifest.fieldID == "stripe",
              manifest.items("widgets").first(where:{ $0.fieldID == "overdue" })?.strings("requires") == ["connector:stripe"],
              let op = item["connectors"]?["stripe"]?.items("operations").first(where:{ $0.fieldID == "overdue" }),
              op.strings("resources") == ["account"], op["execution"]?["profile"]?.fieldID == "stripe",
              let link = client.bindings.first(where:{ $0["id"] == widget["connector"] }),
              link.text("kind") == "connector", link.text("entry") == "stripe", link.flag("enabled"),
              link["installation"] == widget["installation"], link["area"] == widget["area"],
              link["version"]?.intValue != nil, link["version"] == widget["connectorVersion"],
              link.items("projects").isEmpty, link["resources"] == .array([.string(resource)]),
              link["availableOperations"] == nil || link.strings("availableOperations").contains("overdue"),
              let account = client.connections.first(where:{ $0["id"] == link["connection"] }),
              account["installation"] == widget["installation"], UUID(uuidString:account.fieldID) != nil,
              account.text("entry") == "stripe", account.text("declaration") == "stripe",
              account.text("method") == "token", account.text("origin") == "https://api.stripe.com"
        else { return nil }
        self.lease = lease
        self.resource = resource
    }

    @MainActor
    func report(in session: ServiceWidgetSession) -> StripeTileReport? {
        guard session.current(lease), let snapshot = session.snapshot, snapshot.failures.isEmpty,
              snapshot.fields == .object(["resource":.string(resource)]),
              let data = snapshot.data["overdue"] else { return nil }
        return StripeTileReport(data)
    }
}

@MainActor
final class StripeTileFocus {
    private var pending: Route?

    static func applies(_ widget: ComponentJSON, client: ComponentClient) -> Bool {
        guard widget.text("kind") == "widget" else { return false }
        // Claim even a broken binding so it cannot fall through to automatic reads.
        return client.installations.contains {
            $0["id"] == widget["installation"] && $0["manifest"]?.fieldID == "stripe"
        } || client.bindings.contains { $0["id"] == widget["connector"] && $0.text("entry") == "stripe" }
    }

    static func destination(_ widget: ComponentJSON, client: ComponentClient) -> ComponentJSON? {
        guard let target = client.pageDestination("stripe",from:widget),
              let view = client.pages("view").first(where:{ $0.fieldID == target }),
              view["configuration"] == widget["configuration"], view["version"]?.intValue != nil,
              view["connectorVersion"] == widget["connectorVersion"],
              view["expires"].map({ Double($0.intValue ?? 0) > Date.now.timeIntervalSince1970 }) != false,
              let link = client.bindings.first(where:{ $0["id"] == view["connector"] }),
              link["availableOperations"] == nil || link.strings("availableOperations").contains("invoices"),
              let account = client.connections.first(where:{ $0["id"] == link["connection"] }),
              account.strings("serviceOperations").contains("invoices"),
              let item = client.members.first(where:{ $0["id"] == view["installation"] }),
              item["connectors"]?["stripe"]?["purposeUses"]?.strings("invoices").contains("display") == true,
              let op = client.nativeHostOperation(.object(["operation":.string("invoices")]),page:view),
              op.strings("availability").contains("view"), op["execution"]?["profile"]?.fieldID == "stripe"
        else { return nil }
        return view
    }

    func stage(_ widget: ComponentJSON, session: ServiceWidgetSession, access: StripeTileAccess,
               client: ComponentClient) -> Bool {
        pending = nil
        guard access.lease.matches(client,widget:widget), (try? client.visibleWidget(matching:widget)) != nil,
              let report = access.report(in:session), let deadline = session.deadline,
              let view = Self.destination(widget,client:client) else { return false }
        pending = Route(view:view,widgetID:widget.fieldID,access:access,deadline:deadline,from:report.from,to:report.to)
        return true
    }

    func keepOnly(_ selection: WorkspacePage?) {
        if let pending, selection != .component(pending.view.fieldID) { self.pending = nil }
    }

    func take(_ view: ComponentJSON) -> Route? {
        guard view.text("kind") == "view" else { return nil }
        defer { pending = nil }
        return pending?.view == view ? pending : nil
    }

    /// A one-shot filter. No amount, invoice, response or read authorization
    /// crosses from the dashboard to the independently authorized view.
    struct Route {
        fileprivate let view: ComponentJSON
        fileprivate let widgetID: String
        fileprivate let access: StripeTileAccess
        fileprivate let deadline: Date
        fileprivate let from, to: String

        @MainActor
        func prefill(_ form: inout ComponentActionForm, view: ComponentJSON, page: ComponentPage,
                     client: ComponentClient, device: UUID?, connection: Int, online: Bool) -> Bool {
            guard form.fields == .object([:]), form.edited.isEmpty, form.actionID == nil, form.result == nil,
                  self.view == view, .now < deadline,
                  let widget = client.pages("widget").first(where:{ $0.fieldID == widgetID }),
                  StripeTileFocus.destination(widget,client:client) == view,
                  access == StripeTileAccess(client,widget:widget,device:device,connection:connection,
                                             online:online,active:true,visible:true),
                  let reader = StripeNativeAccess(client,binding:view,page:page),
                  reader.account == access.resource, reader.allowed.contains("invoices"),
                  page.sources.isEmpty, page.content["refresh"] == nil,
                  let state = page.content["state"], state["from"] == .string(""), state["to"] == .string(""),
                  state["invoiceState"] == .string("overdue"), state["currency"] == .string(""),
                  state["page"] == .string("1") else { return false }
            form.fields = state.updating("resource",.string(access.resource))
                .updating("from",.string(from)).updating("to",.string(to))
            return true
        }
    }
}

extension EnvironmentValues {
    @Entry var stripeTileFocus: StripeTileFocus? = nil
}
