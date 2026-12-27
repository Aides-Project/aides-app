import AidesCore
import SwiftUI

/// Only this live wrapper receives callbacks. The gallery and the developer
/// preview share the face, never these actions or a connection to the host.
struct WidgetLive: View {
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.componentNavigation) private var route

    let title: String
    let page: ComponentPage
    let data: [String: ComponentJSON]
    let fields: ComponentJSON
    let openDay: ((ComponentJSON) -> Void)?
    let navigate: (String) -> Void
    var result: ComponentJSON?
    var resultAction: String?
    var perform: ((String, ComponentJSON) -> Void)?
    var driveLabels: DriveSourceLabels?
    var webDAVOperations: Set<String> = []
    var cloudflareOperations: Set<String>?
    var showsAttribution = false

    var body: some View {
        let projection = WidgetLiveProjection(page: page, data: data, fields: fields, driveLabels: driveLabels,
                                              webDAVOperations: webDAVOperations, cloudflareOperations: cloudflareOperations)
        let model = projection.model(title: title, size: size, presentation: presentation,
                                     result: result, resultAction: resultAction)
        let controls = projection.controls
        VStack(alignment: .leading, spacing: 4) {
            WidgetFaceContent(model: model)
                .help(model.accessibilityLabel)
            if let openDay, model.state == .normal, let list = controls.first,
               WidgetDaySelection.supports(page.content), let response = data["remaining"], !response.flag("partial") {
                dayAction(projection, list: list, response: response, select: openDay)
                    .controlSize(.small)
                    .accessibilityIdentifier("widget-open-record")
            }
            if let perform, model.state == .normal || model.state == .empty {
                let buttons = projection.buttons
                ForEach(buttons.indices, id: \.self) { index in
                    let node = buttons[index]
                    let action = node.text("action")
                    Button { perform(action, .null) } label: {
                        Text(verbatim: page.localize(node.text("title"))).lineLimit(2)
                    }
                    .buttonStyle(.desktopFlat)
                    .controlSize(.small)
                    .accessibilityIdentifier("component-action-" + action)
                }
            }
            let links = controls.filter { $0.text("type") == "navigation" }
            if !links.isEmpty, let route {
                ComponentPageNavigation(nodes: links, page: page, route: route, navigate: navigate)
            }
            if !showsAttribution, let credit = projection.weatherCredit {
                // A legacy package may carry an unverified plain-text credit.
                // Never turn its text or URLs into an actionable Link.
                Text(verbatim: credit).desktopUIFont(.caption).lineLimit(2)
                    .foregroundStyle(DesktopSecondary()).help(credit)
            }
        }
    }

    @ViewBuilder private func dayAction(_ projection: WidgetLiveProjection, list: ComponentJSON, response: ComponentJSON,
                                        select: @escaping (ComponentJSON) -> Void) -> some View {
        let items = ComponentPage.rows(response)
        let title = ccText("Open record", "打开记录")
        if items.count == 1, let row = items.first {
            Button { select(row) } label: { Text(verbatim: title) }
                .buttonStyle(.desktopFlat)
        } else if items.count > 1 {
            DesktopActionMenu(title) {
                ForEach(items.indices, id: \.self) { index in
                    let row = items[index]
                    if let label = projection.records(list, .array([row]), limit: 1).first {
                        Button { select(row) } label: {
                            Text(verbatim: label.title + "  " + label.value)
                        }
                    }
                }
            }
            // Discard a pending choice when a refresh replaces or reorders records.
            .id(items.map { $0.text("dayKey") })
        }
    }
}

extension WidgetLiveProjection {
    /// The dashboard supports standalone buttons (e.g. Journal's opt-in
    /// titles). Never lift an editor, selection or review step out of a form.
    var buttons: [ComponentJSON] {
        guard page.editor == nil else { return [] }
        return page.controls.filter { node in
            guard node.text("type") == "button",
                  node["visibleWhen"] == nil || fields.flag(node.text("visibleWhen")),
                  let action = page.action(node.text("action")),
                  action["input"] == nil || action["input"] == .object([:]),
                  cloudflareOperations?.contains(action.text("operation")) != false else { return false }
            return ComponentActionForm.ready(action, result: nil, data: data)
        }
    }

    var weatherCredit: String? {
        guard controls.contains(where: {
            $0.text("type") == "text" && $0["text"] == .string("@l10n:weather.credit")
                && $0["source"] == nil && $0["arguments"] == nil
        }) else { return nil }
        return page.localize("@l10n:weather.credit")
    }
}
