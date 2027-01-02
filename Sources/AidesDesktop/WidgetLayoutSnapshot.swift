import AidesCore
import Foundation

/// Presentation only. Nothing in this snapshot authorizes a read or copies a
/// connector, installation, account or page from another Area into this one.
struct WidgetLayoutSnapshot: Equatable {
    struct Member: Equatable {
        let version: Int
        let generation: String
        let placeholder: Bool
    }

    struct Scope: Equatable {
        let format: Int
        let epoch: UUID
        let workspace: String
        let area: UUID
        let revision: Int
        let members: [String: Member]
    }

    let scope: Scope
    private let activeGrants: [String: UUID]?
    let widgetRevision: Int
    let areaRevision: Int
    let columns: Int?
    let items: [WidgetGridItem]
    let names: [String: String]

    @MainActor init?(_ client: ComponentClient) {
        guard let area = client.area, client.project == nil, let catalog = client.catalog,
              let workspace = catalog["workspaceID"]?.stringValue, UUID(uuidString: workspace) != nil,
              let revision = client.revision, revision >= 0,
              let global = client.widgetRevision, global >= 0,
              let layout = catalog["widgetGrid"], let format = layout["version"]?.intValue, [2, 3].contains(format),
              let local = layout["areaRevision"]?.intValue, (0...global).contains(local),
              let rows = layout["items"]?.arrayValue, rows.count <= WidgetGrid.maxItems
        else { return nil }
        var members = [String: Member]()
        var aliases = [String: String]()
        var cards = [WidgetGridItem]()
        for row in rows {
            let id = row.fieldID
            let binding = format == 3 ? row.text("binding") : id
            guard UUID(uuidString: binding)?.uuidString == binding, aliases[id] == nil,
                  let version = row["version"]?.intValue, version > 0,
                  let generation = row["generation"]?.stringValue, UUID(uuidString: generation)?.uuidString == generation,
                  let placeholder = row["placeholder"]?.boolValue, let hidden = row["hidden"]?.boolValue,
                  let size = WidgetGridSize(rawValue: row.text("size")), let name = row["name"]?.stringValue,
                  Self.validName(name) else { return nil }
            guard format == 2 || id == WidgetGridItem.instanceID(bindingID: binding, size: size) else { return nil }
            let member = Member(version: version, generation: generation, placeholder: placeholder)
            if let previous = members[binding], previous != member { return nil }
            members[binding] = member
            aliases[id] = name
            var position: WidgetGridPosition?
            if let r = row["row"]?.intValue, let c = row["column"]?.intValue {
                position = .init(row: r, column: c)
            }
            cards.append(.init(id: id, size: size, order: row["order"]?.intValue ?? .max,
                               position: position, hidden: hidden))
        }
        scope = Scope(format: format, epoch: client.epoch, workspace: workspace, area: area, revision: revision, members: members)
        let visible = Set(cards.filter { !$0.hidden }.map(\.bindingID))
        let grants = Dictionary(uniqueKeysWithValues: visible.compactMap { key in
            client.widgetValues.access(key).map { (key, $0) }
        })
        activeGrants = format == 3 && !visible.isEmpty && grants.count == visible.count &&
            client.widgetValues.publication?.revision == revision ? grants : nil
        areaRevision = local
        widgetRevision = global
        columns = layout["columns"]?.intValue.flatMap { WidgetGrid.columnRange.contains($0) ? $0 : nil }
        items = cards
        names = aliases
    }

    static func validName(_ name: String) -> Bool {
        name.utf8.count <= 512 && name.count <= 80 &&
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// A published data change may advance the catalog during a drag.
    /// Only the unsubmitted pointer gesture can follow it. The actual write
    /// must use the new revision and still pass all host checks.
    func sameDragSurface(as other: Self) -> Bool {
        guard let activeGrants, activeGrants == other.activeGrants else { return false }
        return scope.workspace == other.scope.workspace && scope.area == other.scope.area &&
            scope.members == other.scope.members && areaRevision == other.areaRevision &&
            columns == other.columns && names == other.names && items == other.items
    }

    /// A different Area may change widgetRevision without invalidating a drag.
    func sameLayout(as other: Self) -> Bool {
        scope == other.scope && areaRevision == other.areaRevision && columns == other.columns &&
            names == other.names && items == other.items
    }

    /// Match actual persisted coordinates, never an auto-repaired projection of
    /// them. A host may renumber the legacy order while preserving all anchors.
    func matches(_ result: WidgetLayoutProjection) -> Bool {
        guard columns == result.grid.columns, names == result.names, items.count == result.grid.items.count
        else { return false }
        return items.allSatisfy { item in
            guard let proposed = result.grid[item.id] else { return false }
            return item.hidden == proposed.hidden && item.size == proposed.size && item.position == proposed.position
        }
    }

    func validates(_ receipt: ComponentJSON, for requestID: UUID, after base: Self) -> Bool {
        scope == base.scope && areaRevision > base.widgetRevision &&
            receipt["requestID"]?.stringValue == requestID.uuidString &&
            receipt["area"]?.stringValue == scope.area.uuidString &&
            receipt["areaRevision"]?.intValue == areaRevision && receipt["widgetRevision"]?.intValue == areaRevision
    }

    func payload(_ result: WidgetLayoutProjection, requestID: UUID) throws -> [String: ComponentJSON] {
        guard scope.format == 3, items.allSatisfy({ result.grid[$0.id] != nil }) else { throw WidgetGrid.Failure.invalidIdentity }
        let rows = try result.grid.items.map { item -> ComponentJSON in
            guard let member = scope.members[item.bindingID],
                  item.id == WidgetGridItem.instanceID(bindingID: item.bindingID, size: item.size) else {
                throw WidgetGrid.Failure.invalidIdentity
            }
            var row: [String: ComponentJSON] = [
                "id": .string(item.id), "binding": .string(item.bindingID), "version": .number(Double(member.version)),
                "generation": .string(member.generation), "size": .string(item.size.rawValue),
                "hidden": .bool(item.hidden)
            ]
            if let p = item.position {
                row["row"] = .number(Double(p.row))
                row["column"] = .number(Double(p.column))
            }
            return .object(row)
        }
        return [
            "area": .string(scope.area.uuidString), "workspaceID": .string(scope.workspace),
            "layoutVersion": .number(3), "requestID": .string(requestID.uuidString),
            "widgetRevision": .number(Double(widgetRevision)), "areaRevision": .number(Double(areaRevision)),
            "columns": .number(Double(result.grid.columns)), "items": .array(rows)
        ]
    }
}

struct WidgetLayoutProjection: Equatable {
    var grid: WidgetGrid
    var names: [String: String]

    init(_ snapshot: WidgetLayoutSnapshot, columns: Int) throws {
        grid = try WidgetGrid(projecting: snapshot.items, columns: columns)
        names = snapshot.names
    }

    /// Pre-v2 hosts have no layout capability. Use only the previously
    /// displayable Area pages and never infer a write grant from their fields.
    @MainActor init?(legacy client: ComponentClient, columns: Int) {
        guard client.catalog != nil, client.project == nil, client.area != nil else { return nil }
        let pages = DashboardWidgetAccess.visible(client)
            + client.displayPages("widget").filter { $0["widgetLayout"]?.flag("hidden") == true }
        let items = pages.map { page in
            let layout = page["widgetLayout"]
            return WidgetGridItem(
                id: page.fieldID,
                size: .resolved(layout?["size"]?.stringValue, page["size"]?.stringValue),
                order: layout?["order"]?.intValue ?? page["order"]?.intValue ?? .max,
                hidden: layout?.flag("hidden") == true)
        }
        guard let grid = try? WidgetGrid(projecting: items, columns: columns) else { return nil }
        self.grid = grid
        names = Dictionary(uniqueKeysWithValues: pages.map { ($0.fieldID, $0["widgetLayout"]?.text("name") ?? "") })
    }
}
