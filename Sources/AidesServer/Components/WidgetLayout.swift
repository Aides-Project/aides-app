import AidesCore
import Foundation
import Vapor

/// Presentation is stored apart from settings. A layout edit must never regenerate
/// a binding, acknowledge a replacement connector or change a Run's context grant.
extension ServerState {
    /// Only called for creations in the advanced binding transaction. Disabled
    /// cards may lack a source until enabled, but must already be unplaced then.
    mutating func initializeBoundWidget(_ id: UUID) throws {
        guard let binding = bindings?.first(where: { $0.id == id }) else { throw Abort(.conflict) }
        guard binding.kind == .widget, binding.projects.isEmpty else { return }
        if binding.enabled {
            try initializeActivationWidgets([id])
        } else {
            try hideNewWidgets([binding])
        }
    }

    mutating func initializeActivationWidgets(_ ids: [UUID]) throws {
        let widgets = try ids.map { id in
            let widget = try activeBinding(id)
            guard let definition = installed?[widget.component]?.definition(widget) else { throw Abort(.conflict) }
            try checkPageDependencies(widget, definition: definition)
            return widget
        }
        try hideNewWidgets(widgets)
    }

    /// Both callers are inside the binding transaction. Never infer "new"
    /// from a missing layout: legacy cards have none.
    private mutating func hideNewWidgets(_ widgets: [ComponentBinding]) throws {
        guard let scope = widgets.first else { return }
        let revision = components.widgetRevision ?? 0
        guard revision < 9_007_199_254_740_991 else { throw Abort(.conflict) }
        var layout = components.widgetLayout ?? [:]
        for widget in widgets {
            guard layout[widget.id] == nil, widget.kind == .widget, widget.version == 1,
                  widget.area == scope.area, widget.component == scope.component, widget.projects.isEmpty
            else { throw Abort(.conflict) }
            layout[widget.id] = .object(["hidden": .bool(true)])
        }
        components.widgetLayout = layout
        components.advanceWidgetRevision(to: revision + 1, in: scope.area)
    }

    @discardableResult
    mutating func saveWidgetLayout(_ input: CJ, device: UUID) throws -> CJ {
        guard input["layoutVersion"] == .int(3) else {
            throw Abort(.conflict, reason: "Update Aides to edit this dashboard without losing widget positions.")
        }
        let edit = try WidgetLayoutTransaction(input, device: device, state: self)
        if let saved = try edit.receipt(in: self) { return saved }
        return try edit.commit(input, state: &self)
    }

    /// A layout-only commit invalidates widget reads and notifies clients, but
    /// must not run revise()'s unrelated retention and revocation mutations.
    /// Access checks still enforce deadlines on every read. The dispatcher
    /// and startup handle expired automation data independently of edits.
    mutating func publishWidgetLayout(_ layout: [UUID:CJ], revision: Int, area: UUID) {
        components.widgetLayout = layout
        components.advanceWidgetRevision(to: revision, in: area)
        app.revision += 1
    }
}
