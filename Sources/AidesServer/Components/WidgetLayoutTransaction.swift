import AidesCore
import Foundation
import Vapor

/// Idempotency covers retries from a single authenticated device session.
struct WidgetLayoutTransaction {
    let area: UUID
    let id: UUID
    private let session: String
    private let fingerprint: String?

    init(_ input: CJ, device: UUID, state: ServerState) throws {
        try state.requirePairedDevice(device)
        area = try input.identifier("area")
        id = try input.identifier("requestID")
        try state.requireArea(area)
        let workspace = try input.identifier("workspaceID")
        guard workspace == state.workspaceID else { throw Abort(.conflict) }
        let tokens = state.tokenOwners.filter { $0.value == device }
        session = try TaskBasis.fingerprint([workspace.uuidString, device.uuidString, TaskBasis.fingerprint(tokens)])
        if input["action"] == .string("widgetLayoutReceipt") {
            try input.fields("action area requestID workspaceID", "widgetLayoutReceipt")
            fingerprint = nil
        } else {
            try input.fields("action area requestID workspaceID revision widgetRevision layoutVersion areaRevision columns items",
                             "widgetLayout")
            guard input["action"] == .string("widgetLayout"), input["layoutVersion"] == .int(3),
                  let items = input["items"]?.arrayValue, !items.isEmpty, items.count <= WidgetGrid.maxItems
            else { throw Abort(.badRequest) }
            fingerprint = try TaskBasis.fingerprint(input)
        }
    }

    func receipt(in state: ServerState) throws -> CJ? {
        guard let record = state.components.widgetLayoutReceipts?[id] else { return nil }
        guard record["session"] == .string(session),
              fingerprint == nil || record["fingerprint"]?.stringValue == fingerprint,
              let result = record["result"], result["area"] == .id(area), result["requestID"] == .id(id)
        else { throw Abort(.conflict) }
        return result
    }

    func commit(_ input: CJ, state: inout ServerState) throws -> CJ {
        guard let fingerprint else { throw Abort(.badRequest) }
        let global = state.components.widgetRevision ?? 0
        let local = state.components.widgetAreaRevisions?[area] ?? 0
        guard let revision = input["revision"]?.intValue, revision == state.contextRevision,
              let base = input["widgetRevision"]?.intValue, local >= 0, local <= base, base <= global,
              input["areaRevision"]?.intValue == local, global < 9_007_199_254_740_991
        else { throw Abort(.conflict) }
        guard let columns = input["columns"]?.intValue, WidgetGrid.columnRange.contains(columns),
              let rows = input["items"]?.arrayValue else { throw Abort(.badRequest) }

        // Rebuild the complete editable set, including unavailable-account
        // placeholders. The client cannot release space by omitting a row.
        let members = try state.widgetLayoutMembers(area: area)
        var remaining = Dictionary(uniqueKeysWithValues: members.map { ($0.id, $0) })
        let sources = Dictionary(grouping: members, by: \.binding)
        var items = [WidgetGridItem]()
        var aliases = [String:String]()
        var transitions = 0
        for row in rows {
            try row.fields("id binding version generation size hidden row column", "widgetLayout.items")
            let binding = try row.identifier("binding")
            guard let source = sources[binding]?.first, source.version == row["version"]?.intValue,
                  source.generation == row["generation"]?.uuid else { throw Abort(.conflict) }
            guard let raw = row["size"]?.stringValue, let size = WidgetGridSize(rawValue: raw),
                  let hidden = row["hidden"]?.boolValue else { throw Abort(.badRequest) }
            let key = WidgetGridItem.instanceID(bindingID: binding.uuidString, size: size)
            guard row["id"] == .string(key) else { throw Abort(.conflict) }
            let previous = remaining.removeValue(forKey: key)
            guard previous != nil || !hidden else { throw Abort(.conflict) }
            let wasHidden = previous?.hidden ?? true
            guard !source.placeholder || hidden || !wasHidden else { throw Abort(.forbidden) }
            // A single action moves, places or removes. It cannot swap footprints.
            if wasHidden != hidden { transitions += 1 }
            guard transitions <= 1 else { throw Abort(.conflict) }
            var position: WidgetGridPosition?
            if row["row"] != nil || row["column"] != nil {
                guard let r = row["row"]?.intValue, let c = row["column"]?.intValue else { throw Abort(.badRequest) }
                position = .init(row: r, column: c)
            }
            items.append(.init(id: key, size: size, order: previous?.order ?? .max,
                               position: position, hidden: hidden))
            aliases[key] = previous?.name ?? ""
        }
        guard remaining.isEmpty else { throw Abort(.conflict) }
        guard let grid = try? WidgetGrid(validating: items, columns: columns) else { throw Abort(.badRequest) }

        var layout = state.components.widgetLayout ?? [:]
        let ordered = grid.visible + grid.items.filter(\.hidden)
        var variants = [UUID:[String:CJ]]()
        for (order, item) in ordered.enumerated() {
            guard let key = UUID(uuidString: item.bindingID), let name = aliases[item.id] else { throw Abort(.conflict) }
            var fields: [String:CJ] = ["layoutVersion": .int(3), "size": .string(item.size.rawValue),
                                       "order": .int(order), "name": .string(name), "hidden": .bool(item.hidden)]
            fields["row"] = item.position.map { .int($0.row) }
            fields["column"] = item.position.map { .int($0.column) }
            // Existing binding-level readers see the first visible presentation,
            // or a hidden one only when the last size has been removed.
            if variants[key] == nil { layout[key] = .object(fields) }
            variants[key, default: [:]][item.size.rawValue] = .object(fields)
        }
        for (key, placements) in variants {
            guard var fields = layout[key]?.objectValue else { throw Abort(.conflict) }
            fields["instances"] = .object(placements)
            layout[key] = .object(fields)
        }
        let next = global + 1
        let result = CJ.object(["requestID": .id(id), "area": .id(area),
                                "areaRevision": .int(next), "widgetRevision": .int(next)])
        var records = state.components.widgetLayoutReceipts ?? [:]
        if records.count >= 512, let oldest = records.min(by: {
            ($0.value["result"]?["widgetRevision"]?.intValue ?? 0) < ($1.value["result"]?["widgetRevision"]?.intValue ?? 0)
        }) {
            records[oldest.key] = nil
        }
        // Store no submitted names or coordinates in the recovery ledger.
        records[id] = .object(["session": .string(session), "fingerprint": .string(fingerprint), "result": result])
        state.components.widgetLayoutReceipts = records
        if state.components.widgetColumns == nil { state.components.widgetColumns = [:] }
        state.components.widgetColumns?[area] = columns
        state.publishWidgetLayout(layout, revision: next, area: area)
        return result
    }
}

extension ComponentWorkspace {
    mutating func advanceWidgetRevision(to revision: Int, in area: UUID) {
        widgetRevision = revision
        if widgetAreaRevisions == nil { widgetAreaRevisions = [:] }
        widgetAreaRevisions?[area] = revision
    }
}
