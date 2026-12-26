import AidesCore
import SwiftUI

/// The server returns no organisation identifier on a widget response. Bind
/// the selected tenant to exactly the lease used by the manual read.
struct XeroTileAccess: Equatable {
    let lease: ServiceWidgetLease
    let tenant, accountLabel: String

    @MainActor
    init?(_ client: ComponentClient, widget: ComponentJSON, device: UUID?, connection: Int,
          online: Bool, active: Bool, visible: Bool) {
        guard widget.text("kind") == "widget", widget.text("entry") == "xero",
              let area = client.area, widget.text("area") == area.uuidString,
              let fields = widget["configuration"], fields.objectValue?.count == 1,
              let tenant = fields["resource"]?.stringValue,
              let lease = ServiceWidgetLease(client,binding:widget,online:online,active:active,
                                             visible:visible,device:device,connection:connection),
              lease.kind == .service, lease.permits("week",input:fields),
              let package = client.members.first(where:{ $0["id"] == widget["installation"] }),
              let manifest = package["manifest"], manifest.fieldID == "xero",
              manifest.items("widgets").first(where:{ $0.fieldID == "xero" })?.strings("requires") == ["connector:xero"],
              let op = package["connectors"]?["xero"]?.items("operations").first(where:{ $0.fieldID == "week" }),
              op.strings("resources") == ["tenant"], op["execution"]?["profile"]?.fieldID == "xero",
              let connector = client.bindings.first(where:{ $0["id"] == widget["connector"] }),
              connector.text("entry") == "xero", connector.items("projects").isEmpty,
              connector["availableOperations"] == nil || connector.strings("availableOperations").contains("week"),
              let account = client.connections.first(where:{ $0["id"] == connector["connection"] }),
              XeroNativeAccess.resources(widget,connector:connector,account:account,kind:"widget") == [tenant]
        else { return nil }
        self.lease = lease
        self.tenant = tenant
        self.accountLabel = client.accountLabel(account) + " · " + String(account.fieldID.prefix(8))
    }

    @MainActor
    func week(in session: ServiceWidgetSession) -> XeroTileWeek? {
        guard session.current(lease), let snapshot = session.snapshot, snapshot.failures.isEmpty,
              snapshot.fields == .object(["resource":.string(tenant)]), let data = snapshot.data["week"]
        else { return nil }
        return XeroTileWeek(data)
    }
}

@MainActor
final class XeroTileFocus {
    private var pending: Route?

    static func applies(_ widget: ComponentJSON, client: ComponentClient) -> Bool {
        guard widget.text("kind") == "widget" else { return false }
        // Never let a malformed Xero card fall through to automatic polling.
        return client.installations.contains {
            $0["id"] == widget["installation"] && $0["manifest"]?.fieldID == "xero"
        } || client.bindings.contains { $0["id"] == widget["connector"] && $0.text("entry") == "xero" }
    }

    func stage(_ widget: ComponentJSON, session: ServiceWidgetSession, access: XeroTileAccess,
               client: ComponentClient) -> Bool {
        pending = nil
        guard access.lease.matches(client,widget:widget), let week = access.week(in:session),
              let deadline = session.deadline, let target = client.pageDestination("xero",from:widget),
              let view = client.pages("view").first(where:{ $0.fieldID == target }),
              view["version"]?.intValue != nil, view["connectorVersion"] == widget["connectorVersion"],
              Self.accepts(view,tenant:access.tenant,client:client)
        else { return false }
        pending = Route(view:view,widgetID:widget.fieldID,access:access,deadline:deadline,from:week.from,to:week.to)
        return true
    }

    private static func accepts(_ view: ComponentJSON, tenant: String, client: ComponentClient) -> Bool {
        guard view["expires"].map({ Double($0.intValue ?? 0) > Date.now.timeIntervalSince1970 }) != false,
              view["configuration"] == nil || view["configuration"] == .object([:]) ||
                view["configuration"] == .object(["resource":.string(tenant)]),
              let connector = client.bindings.first(where:{ $0["id"] == view["connector"] }),
              connector["availableOperations"] == nil || connector.strings("availableOperations").contains("invoices"),
              let account = client.connections.first(where:{ $0["id"] == connector["connection"] }),
              account.strings("serviceOperations").contains("invoices"),
              let op = client.nativeHostOperation(.object(["operation":.string("invoices")]),page:view),
              op.strings("availability").contains("view"), op["execution"]?["profile"]?.fieldID == "xero"
        else { return false }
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

    /// Neither the total nor the response is part of the navigation state.
    struct Route {
        fileprivate let view: ComponentJSON
        fileprivate let widgetID: String
        fileprivate let access: XeroTileAccess
        fileprivate let deadline: Date
        fileprivate let from, to: String

        @MainActor
        func prefill(_ form: inout ComponentActionForm, view: ComponentJSON, page: ComponentPage,
                     client: ComponentClient, device: UUID?, connection: Int, online: Bool) -> Bool {
            // The card has unmounted. Re-resolve its visible layout binding and
            // the independent view grant after the asynchronous page request.
            guard form.fields == .object([:]), form.edited.isEmpty, form.actionID == nil, form.result == nil,
                  self.view == view, .now < deadline,
                  let widget = client.pages("widget").first(where:{ $0.fieldID == widgetID }),
                  client.pageDestination("xero",from:widget) == view.fieldID,
                  access == XeroTileAccess(client,widget:widget,device:device,connection:connection,
                                           online:online,active:true,visible:true),
                  XeroTileFocus.accepts(view,tenant:access.tenant,client:client),
                  page.content["presentationVersion"]?.intValue == 4, page.content["refresh"] == nil,
                  let reader = XeroNativeAccess(client,binding:view,page:page),
                  reader.allowed.contains("invoices"), reader.tenants.contains(access.tenant),
                  let state = page.content["state"],
                  state == .object(["resource":.string(""),"from":.string(""),"to":.string(""),
                                    "side":.string("payable"),"id":.string(""),"page":.string("1"),"basis":.string("accrual")])
            else { return false }
            form.fields = state.updating("resource",.string(access.tenant)).updating("side",.string("payable"))
                .updating("from",.string(from)).updating("to",.string(to))
            return true
        }
    }
}

extension EnvironmentValues {
    @Entry var xeroTileFocus: XeroTileFocus? = nil
}
