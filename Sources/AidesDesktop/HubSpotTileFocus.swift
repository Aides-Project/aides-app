import AidesCore
import SwiftUI

/// Only the selected portal can contribute a count. Revalidate the same
/// connector and the unique destination before and after loading its page.
struct HubSpotTileAccess: Equatable {
    let lease: ServiceWidgetLease
    let portal: String
    let widgetID: String
    let view: ComponentJSON
    let expires: Date

    @MainActor
    init?(_ client: ComponentClient, widget: ComponentJSON, device: UUID?, connection: Int,
          online: Bool, active: Bool, visible: Bool) {
        guard HubSpotTileFocus.applies(widget,client:client),
              let lease = ServiceWidgetLease(client,binding:widget,online:online,active:active,visible:visible,
                                               device:device,connection:connection),
              let area = client.area, widget["area"] == .string(area.uuidString),
              let fields = widget["configuration"], fields.objectValue?.count == 1,
              let portal = fields["resource"]?.stringValue, lease.permits("due",input:fields),
              let item = client.members.first(where:{ $0["id"] == widget["installation"] }),
              let manifest = item["manifest"], manifest.fieldID == "hubspot",
              ["widgets","views"].allSatisfy({ kind in
                  manifest.items(kind).first(where:{ $0.fieldID == "hubspot" })?.strings("requires") == ["connector:hubspot"]
              }),
              let op = item["connectors"]?["hubspot"]?.items("operations").first(where:{ $0.fieldID == "due" }),
              let source = client.bindings.first(where:{ $0["id"] == widget["connector"] }),
              let account = client.connections.first(where:{ $0["id"] == source["connection"] }),
              let target = client.pageDestination("hubspot",from:widget),
              let view = client.pages("view").first(where:{ $0.fieldID == target }),
              view["version"]?.intValue != nil, !client.pagePresentation(view).needsReview,
              view["configuration"]?.objectValue?.isEmpty != false,
              [widget,view].allSatisfy({ binding in
                  HubSpotNativeAccess.allowsSource(op,connector:source,account:account,binding:binding,portal:portal)
              }) else { return nil }
        if let expiry = view["expires"] {
            guard let seconds = expiry.intValue, Double(seconds) > Date.now.timeIntervalSince1970 else { return nil }
            expires = Date(timeIntervalSince1970:Double(seconds))
        } else { expires = .distantFuture }
        self.lease = lease
        self.portal = portal
        self.widgetID = widget.fieldID
        self.view = view
    }

    @MainActor
    func prefill(_ form: inout ComponentActionForm, view: ComponentJSON, page: ComponentPage,
                 client: ComponentClient, device: UUID?, connection: Int, online: Bool) -> Bool {
        guard view == self.view,
              let widget = client.pages("widget").first(where:{ $0.fieldID == widgetID }),
              self == Self(client,widget:widget,device:device,connection:connection,online:online,active:true,visible:true),
              let draft = ComponentServiceDraft(client,binding:view,page:page),
              draft.current(client,binding:view,page:page,online:online),
              let access = HubSpotNativeAccess(client,binding:view,page:page),
              access.portal == portal, access.allowed.contains("due"),
              form.fields == page.content["state"], form.actionID == nil, form.result == nil, form.edited.isEmpty
        else { return false }
        form.fields = form.fields.updating("resource",.string(portal))
        return true
    }
}

@MainActor
final class HubSpotTileFocus {
    private var pending: HubSpotTileAccess?

    static func applies(_ widget: ComponentJSON, client: ComponentClient) -> Bool {
        guard widget.text("kind") == "widget" else { return false }
        // Claim broken or revoked HubSpot cards before generic widget loading.
        return client.installations.contains {
            $0["id"] == widget["installation"] && $0["manifest"]?.fieldID == "hubspot"
        } || client.bindings.contains { $0["id"] == widget["connector"] && $0.text("entry") == "hubspot" }
    }

    func stage(_ grant: HubSpotTileAccess, client: ComponentClient, widget: ComponentJSON) -> Bool {
        pending = nil
        guard grant.lease.matches(client,widget:widget), (try? client.visibleWidget(matching:widget)) != nil,
              client.pageDestination("hubspot",from:widget) == grant.view.fieldID,
              client.pages("view").contains(grant.view) else { return false }
        pending = grant
        return true
    }

    func keepOnly(_ selection: WorkspacePage?) {
        if let pending, selection != .component(pending.view.fieldID) { self.pending = nil }
    }

    func take(_ view: ComponentJSON) -> HubSpotTileAccess? {
        guard view.text("kind") == "view" else { return nil }
        defer { pending = nil }
        return pending?.view.fieldID == view.fieldID ? pending : nil
    }
}

extension EnvironmentValues {
    @Entry var hubSpotTileFocus: HubSpotTileFocus? = nil
}
