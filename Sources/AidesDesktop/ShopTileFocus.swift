import AidesCore
import SwiftUI

struct ShopTileAccess: Equatable {
    let lease: ServiceWidgetLease
    let filter: ShopTileFilter
    let accountLabel: String

    @MainActor
    init?(_ client: ComponentClient, widget: ComponentJSON, device: UUID?, connection: Int,
          online: Bool, active: Bool, visible: Bool) {
        guard ShopTileFocus.applies(widget,client:client),
              let scope = ServiceWidgetLease(client,binding:widget,online:online,active:active,visible:visible,
                                             device:device,connection:connection),
              let area = client.area, widget.text("area") == area.uuidString,
              let fields = widget["configuration"], let filter = ShopTileFilter(fields),
              scope.permits("low",input:fields),
              let item = client.members.first(where:{ $0["id"] == widget["installation"] }),
              item["manifest"]?.fieldID == "shopify",
              item["manifest"]?.items("widgets").first(where:{ $0.fieldID == "shopify" })?.strings("requires") ==
                ["connector:shopify"],
              let operation = item["connectors"]?["shopify"]?.items("operations").first(where:{ $0.fieldID == "low" }),
              let source = client.bindings.first(where:{ $0["id"] == widget["connector"] }),
              let account = client.connections.first(where:{ $0["id"] == source["connection"] }),
              ShopNativeAccess.allowsSource(operation,connector:source,account:account,binding:widget,shop:filter.shop)
        else { return nil }
        self.lease = scope
        self.filter = filter
        self.accountLabel = client.accountLabel(account) + " · " + String(account.fieldID.prefix(8))
    }
}

/// A click carries only local preferences, never results or permission to read.
/// Resolve the destination once on click and again after its layout arrives.
@MainActor
final class ShopTileFocus {
    private var pending: Route?

    static func applies(_ widget: ComponentJSON, client: ComponentClient) -> Bool {
        guard widget.text("kind") == "widget" else { return false }
        // Claim even a malformed Shopify card to prevent automatic service reads.
        return client.installations.contains {
            $0["id"] == widget["installation"] && $0["manifest"]?.fieldID == "shopify"
        } || client.bindings.contains { $0["id"] == widget["connector"] && $0.text("entry") == "shopify" }
    }

    func stage(_ widget: ComponentJSON, access: ShopTileAccess, client: ComponentClient) -> Bool {
        pending = nil
        guard access.lease.matches(client,widget:widget), (try? client.visibleWidget(matching:widget)) != nil,
              let id = client.pageDestination("shopify",from:widget),
              let view = client.pages("view").first(where:{ $0.fieldID == id }),
              let version = view["version"]?.intValue,
              view["connectorVersion"] == widget["connectorVersion"],
              view["expires"].map({ Double($0.intValue ?? 0) > Date.now.timeIntervalSince1970 }) != false
        else { return false }
        pending = Route(target:id,version:version,widgetID:widget.fieldID,access:access)
        return true
    }

    func keepOnly(_ selection: WorkspacePage?) {
        if let pending, selection != .component(pending.target) { self.pending = nil }
    }

    func take(_ view: ComponentJSON) -> Route? {
        guard view.text("kind") == "view" else { return nil }
        defer { pending = nil }
        return pending?.target == view.fieldID ? pending : nil
    }

    struct Route {
        fileprivate let target: String
        fileprivate let version: Int
        fileprivate let widgetID: String
        fileprivate let access: ShopTileAccess

        @MainActor
        func prefill(_ form: inout ComponentActionForm, view: ComponentJSON, page: ComponentPage,
                     client: ComponentClient, device: UUID?, connection: Int, online: Bool) -> Bool {
            // The original card is now unmounted. Verify that it is still enabled
            // and visible in the layout, without mounting it or starting a read.
            guard view.fieldID == target, view["version"]?.intValue == version,
                  let widget = client.pages("widget").first(where:{ $0.fieldID == widgetID }),
                  client.pageDestination("shopify",from:widget) == target,
                  access == ShopTileAccess(client,widget:widget,device:device,connection:connection,
                                           online:online,active:true,visible:true),
                  let draft = ComponentServiceDraft(client,binding:view,page:page),
                  draft.current(client,binding:view,page:page,online:online),
                  let viewAccess = ShopNativeAccess(client,binding:view,page:page),
                  viewAccess.shop == access.filter.shop, viewAccess.allowed.contains("low"),
                  form.fields == page.content["state"], form.actionID == nil, form.result == nil, form.edited.isEmpty,
                  form.fields["resource"] == .string(""), form.fields["location"] == .string(""),
                  form.fields["threshold"] == .string("5"), form.fields["page"] == .string("1") else { return false }
            form.fields = form.fields.updating("resource",.string(access.filter.shop))
                .updating("location",.string(access.filter.location))
                .updating("threshold",.string(String(access.filter.threshold)))
            return true
        }
    }
}

extension EnvironmentValues {
    @Entry var shopTileFocus: ShopTileFocus? = nil
}
