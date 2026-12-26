import AidesCore
import SwiftUI

/// Only the dashboard title can stage a one-shot location. Do not pass results,
/// task IDs, form values or authorization from a widget to a project page.
@MainActor
final class ProjectWidgetFocus {
    private var pending: Route?

    static func applies(_ widget: ComponentJSON, client: ComponentClient) -> Bool {
        widget.text("kind") == "widget" && client.installations.contains {
            $0["id"] == widget["installation"] && $0["manifest"]?.fieldID == "project-management"
        }
    }

    func stage(_ widget: ComponentJSON, page: ComponentPage, client: ComponentClient, device: UUID?) -> Bool {
        pending = nil
        let entry = widget.text("entry")
        guard page.content.text("target") == entry, page.sources.count == 1,
              let list = ProjectRowSelection.lists[entry], let source = page.sources.first,
              source.fieldID == list, source.text("operation") == list,
              source["input"] == .object(["resource":.string("$state.resource"),"period":.string("upcoming"),
                                           "zone":.string("$state.zone")]),
              page.content.items("actions").isEmpty, page.content["state"] == nil,
              let id = client.pageDestination(entry, from:widget),
              let view = client.pages("view").first(where:{ $0.fieldID == id }),
              let route = Route(widget, view:view, client:client, device:device) else { return false }
        pending = route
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

    struct Route: Equatable {
        let target: String
        private let epoch, device: UUID
        private let workspace, installation, generation, source, connector, account: String
        private let widgetVersion, viewVersion, connectorVersion: Int

        @MainActor
        fileprivate init?(_ widget: ComponentJSON, view: ComponentJSON, client: ComponentClient, device: UUID?) {
            let entry = widget.text("entry")
            guard let device, client.areaEnabled, client.project == nil, client.chatProject == nil,
                  let workspace = client.catalog?["workspaceID"]?.stringValue, !workspace.isEmpty,
                  ProjectWidgetFocus.applies(widget,client:client),
                  (try? client.visibleWidget(matching:widget)) != nil,
                  let package = client.members.first(where:{ $0["id"] == widget["installation"] }),
                  !package.flag("invalid"), !package.flag("incompatible"),
                  let generation = package["generation"]?.stringValue, !generation.isEmpty,
                  let widgetVersion = widget["version"]?.intValue, let viewVersion = view["version"]?.intValue,
                  client.pageDestination(entry, from:widget) == view.fieldID,
                  let link = client.bindings.first(where:{ $0["id"] == widget["connector"] }),
                  link.text("kind") == "connector", link.items("projects").isEmpty,
                  let connectorVersion = link["version"]?.intValue, widget["connectorVersion"] == link["version"],
                  let account = link["connection"]?.stringValue, client.catalog?["accountAccess"]?[account] != nil,
                  client.accountStatus(account) == .active,
                  [widget,view,link].allSatisfy({ ($0["expires"]?.intValue).map { Double($0) > Date.now.timeIntervalSince1970 } ?? true }),
                  let config = widget["configuration"], config.objectValue?.count == 2,
                  config.text("resource").hasPrefix(entry + "."), config.text("zone").utf8.count <= 64,
                  TimeZone(identifier:config.text("zone")) != nil,
                  let list = ProjectRowSelection.lists[entry] else { return nil }
            let action = ComponentJSON.object(["id":.string(list),"operation":.string(list)])
            guard client.projectGrant(action,binding:view,resource:config.text("resource")),
                  client.nativeHostOperation(action,page:view)?.strings("availability").contains("widget") == true
            else { return nil }
            self.device = device
            self.epoch = client.epoch
            self.workspace = workspace
            self.installation = package.fieldID
            self.generation = generation
            self.source = widget.fieldID
            self.target = view.fieldID
            self.connector = link.fieldID
            self.account = account
            self.widgetVersion = widgetVersion
            self.viewVersion = viewVersion
            self.connectorVersion = connectorVersion
        }

        /// Re-resolve after the page request. A location can initialize only a
        /// pristine form with no automatic sources, selection or pending edit.
        @MainActor
        func prefill(_ form: inout ComponentActionForm, view: ComponentJSON, page: ComponentPage,
                     client: ComponentClient, device: UUID?, online: Bool) -> Bool {
            guard page.sources.isEmpty, let draft = ComponentServiceDraft(client,binding:view,page:page),
                  draft.current(client,binding:view,page:page,online:online),
                  let widget = client.pages("widget").first(where:{ $0.fieldID == source }),
                  self == Self(widget,view:view,client:client,device:device),
                  let config = widget["configuration"], let list = ProjectRowSelection.lists[view.text("entry")],
                  let action = page.action(list), action.text("operation") == list,
                  ["resource","zone","period","page"].allSatisfy({ action["input"]?[$0] == .string("$state." + $0) }),
                  form.actionID == nil, form.edited.isEmpty, form.result == nil, form.fields == page.content["state"],
                  form.fields["resource"] == .string(""), form.fields["zone"] == .string("UTC"),
                  form.fields["period"] == .string("upcoming"), form.fields["page"] == .string("1"),
                  form.fields["selected"] == .bool(false), form.fields["id"] == .string("") else { return false }
            form.fields = form.fields.updating("resource",config["resource"]).updating("zone",config["zone"])
            return true
        }
    }
}

extension EnvironmentValues {
    @Entry var projectWidgetFocus: ProjectWidgetFocus? = nil
}
