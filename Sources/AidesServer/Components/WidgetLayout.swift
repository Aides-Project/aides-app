import AidesCore
import Foundation
import Vapor

/// Presentation is stored apart from settings. A layout edit must never regenerate
/// a binding, acknowledge a replacement connector or change a Run's context grant.
extension ServerState {
    /// Called once inside the activation transaction, which already revised the
    /// workspace. Never infer "new" from a missing layout: legacy cards have none.
    mutating func initializeActivationWidgets(_ ids: [UUID]) throws {
        guard let first = ids.first else { return }
        let revision = components.widgetRevision ?? 0
        guard revision < 9_007_199_254_740_991, let scope = bindings?.first(where: { $0.id == first }) else {
            throw Abort(.conflict)
        }
        var layout = components.widgetLayout ?? [:]
        for id in ids {
            let widget = try activeBinding(id)
            guard layout[id] == nil, widget.kind == .widget, widget.version == 1,
                  widget.area == scope.area, widget.component == scope.component,
                  widget.projects.isEmpty, let definition = installed?[widget.component]?.definition(widget)
            else { throw Abort(.conflict) }
            try checkPageDependencies(widget, definition: definition)
            layout[id] = .object(["hidden": .bool(true)])
        }
        components.widgetLayout = layout
        components.advanceWidgetRevision(to: revision + 1, in: scope.area)
    }

    @discardableResult
    mutating func saveWidgetLayout(_ input: CJ, device: UUID) throws -> CJ {
        if input["layoutVersion"] != nil {
            let edit = try WidgetLayoutTransaction(input, device: device, state: self)
            if let saved = try edit.receipt(in: self) { return saved }
            return try edit.commit(input, state: &self)
        }
        try requirePairedDevice(device)
        let area = try input.identifier("area")
        try requireArea(area)
        let revision = components.widgetRevision ?? 0
        guard input["revision"]?.intValue == contextRevision, input["widgetRevision"]?.intValue == revision,
              revision < 9_007_199_254_740_991 else { throw Abort(.conflict) }
        guard let fields = input.objectValue, Set(fields.keys) == ["action", "area", "revision", "widgetRevision", "items"],
              input["action"] == .string("widgetLayout"),
              let items = input["items"]?.arrayValue, !items.isEmpty, items.count <= WidgetGrid.maxItems
        else { throw Abort(.badRequest) }
        guard components.widgetColumns?[area] == nil, !(bindings ?? []).contains(where: {
            guard $0.kind == .widget, $0.area == area, let saved = components.widgetLayout?[$0.id] else { return false }
            return saved["layoutVersion"] != nil || saved["row"] != nil || saved["column"] != nil
        }) else {
            throw Abort(.conflict, reason: "Update Aides to edit this dashboard without losing widget positions.")
        }
        // Backward-compatible edits are one-dimensional only. Existing
        // clients may omit unavailable cards. Never touch omitted records.
        let members = try widgetLayoutMembers(area: area)
        var remaining = Dictionary(uniqueKeysWithValues: members.map { ($0.id, $0) })
        var layout = components.widgetLayout ?? [:]
        for (order, item) in items.enumerated() {
            let id = try item.identifier("id")
            guard let fields = item.objectValue, Set(fields.keys) == ["id", "version", "size", "name", "hidden"],
                  let size = item["size"]?.stringValue, WidgetGridSize(rawValue: size) != nil,
                  let name = WidgetLayoutMember.alias(item["name"]),
                  let hidden = item["hidden"]?.boolValue else { throw Abort(.badRequest) }
            guard let member = remaining.removeValue(forKey: id), member.version == item["version"]?.intValue,
                  !member.placeholder || hidden || !member.hidden else { throw Abort(.conflict) }
            layout[id] = .object(["order": .int(order), "size": .string(size), "hidden": .bool(hidden),
                                  "name": .string(name)])
        }
        publishWidgetLayout(layout, revision: revision + 1, area: area)
        return .object([:])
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
