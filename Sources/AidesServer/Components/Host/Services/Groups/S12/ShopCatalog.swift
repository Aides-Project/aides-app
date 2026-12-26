import AidesCore
import Foundation

/// Build a new projection for every row. Neither provider metadata nor extra
/// fields (including errors, contact details and cursors) enter the UI.
struct ShopCatalog {
    let read: ShopRead
    var seen = Set<String>()
    var warehouse: String?
    var unknown = 0
    var untracked = 0
    var parentTracked: Bool?

    private func id(_ node: CJ?, _ type: String) throws -> String {
        let prefix = "gid://shopify/" + type + "/"
        guard let value = node?["id"]?.stringValue, value.hasPrefix(prefix) else { throw ComponentAdapterError.invalid }
        return try ShopRead.numericID(String(value.dropFirst(prefix.count)))
    }

    private func text(_ field: CJ?) throws -> String {
        guard let value = field?.stringValue else { throw ComponentAdapterError.invalid }
        try HostAccount.validate(value, limit: 1024)
        return value
    }

    private func updated(_ node: CJ) throws -> CJ {
        let value = try text(node["updatedAt"])
        guard value.utf8.count <= 48,
              (try? Date(value, strategy:.iso8601)) != nil ||
              (try? Date(value, strategy:Date.ISO8601FormatStyle(includingFractionalSeconds: true))) != nil
        else { throw ComponentAdapterError.invalid }
        return .string(value)
    }

    private func original(_ path: String) -> CJ { .string("https://" + read.shop + "/admin/" + path) }

    mutating func connection(_ data: CJ) throws -> CJ {
        if read.kind == .low {
            guard let location = data["warehouse"], location["isActive"] == .bool(true),
                  try id(location, "Location") == read.selectedID else { throw ComponentAdapterError.denied }
            let name = try text(location["name"])
            guard warehouse == nil || warehouse == name else { throw ComponentAdapterError.conflict }
            warehouse = name
        }
        let root: CJ
        if read.kind == .variants || read.kind == .levels {
            guard let parent = data["parent"], parent != .null,
                  try id(parent, read.kind == .levels ? "InventoryItem" : "Product") == read.selectedID
            else { throw ComponentAdapterError.denied }
            if read.kind == .levels {
                guard let tracked = parent["tracked"]?.boolValue else { throw ComponentAdapterError.invalid }
                guard parentTracked == nil || parentTracked == tracked else { throw ComponentAdapterError.conflict }
                parentTracked = tracked
            }
            root = parent
        } else { root = data }
        guard let connection = root["rows"] else { throw ComponentAdapterError.invalid }
        unknown = 0
        untracked = 0
        return connection
    }

    private mutating func stock(_ level: CJ?, tracked: Bool, active: Bool, row: inout [String:CJ]) throws {
        // Zero and negative quantities are valid. Missing levels, missing
        // fields and untracked items must never participate as implicit zeroes.
        guard tracked else { row["state"] = .string("untracked"); return }
        guard let level, level != .null, active else {
            row["state"] = .string(active ? "unknown" : "inactive")
            unknown += 1
            return
        }
        row["updated"] = try updated(level)
        guard let values = level["quantities"]?.arrayValue, values.count <= 2 else { throw ComponentAdapterError.invalid }
        for value in values {
            guard let name = value["name"]?.stringValue, ["available", "on_hand"].contains(name),
                  let quantity = value["quantity"]?.intValue, Int32(exactly:quantity) != nil
            else { throw ComponentAdapterError.invalid }
            let key = name == "available" ? "available" : "onHand"
            guard row[key] == nil else { throw ComponentAdapterError.invalid }
            row[key] = .int(quantity)
        }
        let complete = row["available"] != nil && row["onHand"] != nil
        row["state"] = .string(complete ? "known" : "unknown")
        if !complete { unknown += 1 }
    }

    mutating func project(_ node: CJ) throws -> CJ? {
        let key: String
        var row = [String:CJ]()
        switch read.kind {
        case .products:
            key = try id(node, "Product")
            let state = try text(node["status"])
            guard ["ACTIVE","ARCHIVED","DRAFT","UNLISTED"].contains(state) else { throw ComponentAdapterError.invalid }
            row = ["title":.string(try text(node["title"])), "state":.string(state),
                   "updated":try updated(node), "url":original("products/" + key)]
        case .locations, .levels:
            guard let location = read.kind == .levels ? node["location"] : node,
                  let active = location["isActive"]?.boolValue else { throw ComponentAdapterError.invalid }
            key = try id(location, "Location")
            row = ["location":.string(key), "title":.string(try text(location["name"])),
                   "active":.bool(active), "url":original("settings/locations/" + key)]
            if read.kind == .levels {
                guard let item = read.selectedID, let tracked = parentTracked, let enabled = node["isActive"]?.boolValue
                else { throw ComponentAdapterError.invalid }
                row["tracked"] = .bool(tracked)
                row["item"] = .string(item)
                row["active"] = .bool(active && enabled)
                row["updated"] = try updated(node)
                try stock(node, tracked:tracked, active:active && enabled, row:&row)
            }
        case .inventory, .variants, .low:
            guard let item = read.kind == .inventory ? node : node["inventoryItem"],
                  let tracked = item["tracked"]?.boolValue else { throw ComponentAdapterError.invalid }
            let itemID = try id(item, "InventoryItem")
            row = ["item":.string(itemID), "tracked":.bool(tracked), "updated":try updated(node)]
            if let sku = item["sku"], sku != .null, sku != .string("") { row["sku"] = .string(try text(sku)) }
            if read.kind == .inventory {
                key = itemID
                row["title"] = row["sku"] ?? .string(itemID)
            } else {
                key = try id(node, "ProductVariant")
                let product = try id(node["product"], "Product")
                guard read.kind != .variants || product == read.selectedID else { throw ComponentAdapterError.denied }
                row["product"] = .string(product)
                row["title"] = .string(try text(node["displayName"]))
                row["url"] = original("products/" + product + "/variants/" + key)
                if read.kind == .low {
                    let level = item["inventoryLevel"]
                    if let level, level != .null {
                        guard try id(level["location"], "Location") == read.selectedID,
                              level["isActive"]?.boolValue != nil else { throw ComponentAdapterError.denied }
                    }
                    row["location"] = read.selectedID.map(CJ.string)
                    try stock(level, tracked:tracked, active:level?["isActive"] != .bool(false), row:&row)
                }
            }
        }
        guard seen.insert(key).inserted else { throw ComponentAdapterError.conflict }
        if row["tracked"] == .bool(false) { untracked += 1 }
        if read.kind == .low {
            guard let available = row["available"]?.intValue, available < read.threshold else { return nil }
        }
        row["id"] = .string(key)
        return .object(row)
    }
}
