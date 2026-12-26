import AidesCore
import Foundation

/// Only these three preferences are stored in the local widget binding.
/// Missing fields cannot select a default shop, location or a broader filter.
@MainActor
struct ShopTileFilter: Equatable {
    let shop, location: String
    let threshold: Int

    init?(_ fields: ComponentJSON?) {
        guard let fields, fields.objectValue?.count == 3,
              ShopNativeAccess.validShop(fields.text("resource")),
              ShopNativeRead.validID(fields.text("location")),
              let limit = fields["threshold"]?.intValue, (-999999...999999).contains(limit)
        else { return nil }
        shop = fields.text("resource")
        location = fields.text("location")
        threshold = limit
    }

    /// Check the declaration before the shared loader invokes any source.
    func validate(_ page: ComponentPage) throws {
        guard page.content.text("target") == "shopify", page.editor == nil,
              page.content["refresh"] == nil, page.content["state"] == nil,
              page.content.items("actions").isEmpty, page.sources.count == 1,
              let source = page.sources.first, source.fieldID == "low", source.text("operation") == "low",
              source["input"] == .object(["resource":.string("$state.resource"),
                                          "location":.string("$state.location"),
                                          "threshold":.string("$state.threshold")])
        else { throw ComponentPage.Invalid.unsupported }
    }
}

/// A first page can contain no matches even though later pages have stock.
/// Project only the quantities and variant identities needed on the card.
struct ShopTileStock {
    struct Variant: Identifiable {
        let id, title: String
        let available: Int
    }
    let warehouse: String
    let asOf: Date
    let variants: [Variant]
    let checked, unknown, untracked: Int
    let hasMore: Bool

    @MainActor
    init?(_ data: ComponentJSON, filter: ShopTileFilter) {
        guard data.text("source") == "Shopify", data.text("resource") == filter.shop,
              data.text("location") == filter.location, data["threshold"]?.intValue == filter.threshold,
              data["page"]?.intValue == 1, data["next"] == nil || data["next"]?.intValue == 2,
              let instant = try? Date(data.text("asOf"), strategy:.iso8601),
              let warehouse = Self.label(data["warehouse"]),
              let checked = data["checked"]?.intValue, (0...25).contains(checked),
              let unknown = data["unknown"]?.intValue, (0...checked).contains(unknown),
              let untracked = data["untracked"]?.intValue, (0...(checked - unknown)).contains(untracked),
              let rows = data["items"]?.arrayValue, rows.count <= checked - untracked,
              data.text("status") == (data["next"] != nil || unknown > 0 ? "partial" : rows.isEmpty ? "empty" : "ok")
        else { return nil }
        var ids = Set<String>(), variants = [Variant]()
        var incomplete = 0
        for row in rows {
            guard ShopNativeRead.validID(row.fieldID), ids.insert(row.fieldID).inserted,
                  let title = Self.label(row["title"]), row.text("location") == filter.location,
                  row.flag("tracked"), let available = row["available"]?.intValue,
                  Int32(exactly:available) != nil, available < filter.threshold else { return nil }
            // Missing on-hand stock does not invalidate a measured available quantity.
            if row["onHand"] == nil {
                guard row.text("state") == "unknown" else { return nil }
                incomplete += 1
            } else {
                guard row.text("state") == "known", row["onHand"]?.intValue != nil else { return nil }
            }
            variants.append(Variant(id:row.fieldID,title:title,available:available))
        }
        guard incomplete <= unknown, rows.count - incomplete <= checked - unknown - untracked else { return nil }
        self.warehouse = warehouse
        self.asOf = instant
        self.checked = checked
        self.unknown = unknown
        self.untracked = untracked
        self.hasMore = data["next"] != nil
        self.variants = variants
    }

    private static func label(_ field: ComponentJSON?) -> String? {
        guard let value = field?.stringValue, !value.trimmed.isEmpty, value.utf8.count <= 1024,
              value.rangeOfCharacter(from:.controlCharacters) == nil else { return nil }
        return value
    }
}
