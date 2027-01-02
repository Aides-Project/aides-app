import AidesCore
import Foundation
import Vapor

/// Neither a binding nor an execution grant. Rebuild this set from current
/// host state in the write transaction, even if the client sent every row.
struct WidgetLayoutMember {
    let binding: UUID
    var id: String { WidgetGridItem.instanceID(bindingID: binding.uuidString, size: size) }
    let version: Int
    let generation: UUID
    let placeholder: Bool
    let size: WidgetGridSize
    let order: Int?
    let position: WidgetGridPosition?
    let name: String
    let hidden: Bool

    var projection: CJ {
        var row: [String:CJ] = [
            "id": .string(id), "binding": .id(binding), "version": .int(version), "generation": .id(generation),
            "placeholder": .bool(placeholder), "size": .string(size.rawValue),
            "hidden": .bool(hidden), "name": .string(name)
        ]
        row["order"] = order.map(CJ.int)
        row["row"] = position.map { .int($0.row) }
        row["column"] = position.map { .int($0.column) }
        return .object(row)
    }

    static func alias(_ value: CJ?) -> String? {
        guard let name = value?.stringValue, name.utf8.count <= 512, name.count <= 80,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension ServerState {
    /// A legacy dashboard has no reference width. Leave unplaced instances
    /// unanchored until the client knows its width, without mutating the store.
    func widgetGridCatalog(area: UUID) -> CJ? {
        guard let members = try? widgetLayoutMembers(area: area) else { return nil }
        var fields: [String:CJ] = [
            "version": .int(3), "areaRevision": .int(components.widgetAreaRevisions?[area] ?? 0),
            "items": .array(members.map(\.projection))
        ]
        if let columns = components.widgetColumns?[area], WidgetGrid.columnRange.contains(columns) {
            fields["columns"] = .int(columns)
        }
        return .object(fields)
    }

    func widgetLayoutMembers(area: UUID) throws -> [WidgetLayoutMember] {
        try requireArea(area)
        var members = [WidgetLayoutMember]()
        // IDs key both layout and source settings globally. Detect even a
        // cross-Area collision before looking up either record by ID.
        var byID = [UUID:ComponentBinding]()
        var ambiguous = Set<UUID>()
        for binding in bindings ?? [] {
            if byID.updateValue(binding, forKey: binding.id) != nil { ambiguous.insert(binding.id) }
        }
        for widget in bindings ?? [] where widget.area == area && widget.kind == .widget && widget.projects.isEmpty {
            guard !ambiguous.contains(widget.id) else { throw Abort(.conflict) }
            guard widget.enabled, widget.version > 0, widget.generation != nil,
                  let package = installed?[widget.component], package.installation?.uuidString == widget.component,
                  let generation = package.generation, let definition = package.definition(widget) else { continue }
            let settings = components.settings[widget.id]
            let connector = settings?["connector"]?.uuid
            if let connector, ambiguous.contains(connector) { throw Abort(.conflict) }
            let placeholder: Bool
            if let connector, let source = byID[connector],
               unavailablePage(widget, connector: source) {
                placeholder = true
            } else {
                // Revoked, expired, disabled or stale bindings are omitted.
                // Preserve their stored layout without reserving active space.
                guard (try? activeBinding(widget.id)) != nil,
                      (try? checkPageDependencies(widget, definition: definition)) != nil else { continue }
                placeholder = false
            }
            let record = components.widgetLayout?[widget.id]
            let placements: [CJ?]
            if record?["layoutVersion"] == .int(3) {
                guard let variants = record?["instances"]?.objectValue, !variants.isEmpty,
                      variants.allSatisfy({ key, value in
                          WidgetGridSize(rawValue: key) != nil && value["size"] == .string(key) &&
                          value["layoutVersion"] == .int(3) && value["hidden"]?.boolValue != nil
                      }), record?["hidden"] == .bool(variants.values.allSatisfy { $0["hidden"] == .bool(true) })
                else { throw Abort(.conflict) }
                placements = variants.values.map { $0 }
            } else {
                // Legacy size, anchor, name and visibility belong to exactly one instance.
                placements = [record]
            }
            for layout in placements {
                guard members.count < WidgetGrid.maxItems else { throw Abort(.conflict) }
                let size = WidgetGridSize.resolved(layout?["size"]?.stringValue, settings?["size"]?.stringValue,
                                                   definition["size"]?.stringValue)
                let position: WidgetGridPosition?
                if [2, 3].contains(layout?["layoutVersion"]?.intValue ?? 0),
                   let columns = components.widgetColumns?[area], WidgetGrid.columnRange.contains(columns),
                   let row = layout?["row"]?.intValue, let column = layout?["column"]?.intValue,
                   row >= 0, row <= WidgetGrid.maxRows - size.rows,
                   column >= 0, column <= columns - size.columns {
                    position = .init(row: row, column: column)
                } else {
                    position = nil
                }
                members.append(.init(binding: widget.id, version: widget.version, generation: generation, placeholder: placeholder,
                                     size: size, order: layout?["order"]?.intValue ?? settings?["order"]?.intValue,
                                     position: position, name: WidgetLayoutMember.alias(layout?["name"]) ?? "",
                                     hidden: layout?["hidden"] == .bool(true)))
            }
        }
        return members.sorted { ($0.order ?? .max, $0.id) < ($1.order ?? .max, $1.id) }
    }
}
