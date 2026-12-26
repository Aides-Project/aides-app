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
        guard revision < Int.max, let scope = bindings?.first(where: { $0.id == first }) else {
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
        components.widgetRevision = revision + 1
    }

    mutating func saveWidgetLayout(_ input: CJ, device: UUID) throws {
        try requirePairedDevice(device)
        let area = try input.identifier("area")
        try requireArea(area)
        let revision = components.widgetRevision ?? 0
        guard input["revision"]?.intValue == contextRevision, input["widgetRevision"]?.intValue == revision,
              revision < Int.max else { throw Abort(.conflict) }
        guard let fields = input.objectValue, Set(fields.keys) == ["action", "area", "revision", "widgetRevision", "items"],
              let items = input["items"]?.arrayValue, !items.isEmpty, items.count <= (bindings ?? []).count
        else { throw Abort(.badRequest) }

        var layout = components.widgetLayout ?? [:]
        var seen = Set<UUID>()
        for (order, item) in items.enumerated() {
            let id = try item.identifier("id")
            guard seen.insert(id).inserted,
                  let fields = item.objectValue, Set(fields.keys) == ["id", "version", "size", "name", "hidden"],
                  let size = item["size"]?.stringValue, ["small", "medium", "large"].contains(size),
                  let name = item["name"]?.stringValue, name.count <= 80, name.utf8.count <= 512,
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  let hidden = item["hidden"]?.boolValue else { throw Abort(.badRequest) }
            guard let widget = bindings?.first(where: { $0.id == id }), widget.area == area, widget.kind == .widget, widget.projects.isEmpty,
                  widget.version == item["version"]?.intValue,
                  let definition = installed?[widget.component]?.definition(widget) else { throw Abort(.conflict) }
            if let connector = components.settings[widget.id]?["connector"]?.uuid,
               let source = bindings?.first(where: { $0.id == connector }),
               unavailablePage(widget, connector: source) {
                // A disabled account only permits edits to this existing
                // placeholder's presentation, never an operation or rebind.
                try requireMember(widget.component, in: area)
            } else {
                _ = try activeBinding(id)
                try checkPageDependencies(widget, definition: definition)
            }
            layout[id] = .object(["order": .int(order), "size": .string(size), "hidden": .bool(hidden),
                                  "name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines))])
        }
        components.widgetLayout = layout
        components.widgetRevision = revision + 1
        revise()
    }
}
