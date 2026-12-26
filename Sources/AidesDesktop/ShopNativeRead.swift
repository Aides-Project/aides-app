import AidesCore
import Foundation

/// IDs are opaque strings even when all their digits fit into a Double.
struct ShopNativeRead: Equatable {
    let name: String
    let input: ComponentJSON
    var page: Int { input["page"]?.intValue ?? 1 }

    static func validID(_ value: String) -> Bool {
        value.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil && UInt64(value) != nil
    }

    static func integer(_ text: String, in range: ClosedRange<Int>) -> ComponentJSON? {
        guard let value = Int(text), String(value) == text, range.contains(value) else { return nil }
        return .number(Double(value))
    }

    fileprivate init?(_ name: String, input: ComponentJSON) {
        guard let keys = ShopNativeAccess.inputs[name], let fields = input.objectValue, Set(fields.keys) == keys,
              ShopNativeAccess.validShop(input.text("resource")),
              let page = input["page"]?.intValue, (1...10).contains(page) else { return nil }
        for key in ["product","item","location"] where keys.contains(key) {
            guard Self.validID(input.text(key)) else { return nil }
        }
        if name == "orders" {
            guard let days = input["days"]?.intValue, (1...60).contains(days) else { return nil }
        }
        if name == "low" {
            guard let threshold = input["threshold"]?.intValue, (-999999...999999).contains(threshold) else { return nil }
        }
        self.name = name
        self.input = input
    }

    static func first(_ name: String, shop: String, days: String = "60") -> Self? {
        var fields: [String:ComponentJSON] = ["resource":.string(shop),"page":.number(1)]
        if name == "orders" { fields["days"] = integer(days,in:1...60) }
        return Self(name,input:.object(fields))
    }

    static func low(shop: String, location: String, threshold: String) -> Self? {
        guard let limit = integer(threshold,in:-999999...999999) else { return nil }
        return Self("low",input:.object(["resource":.string(shop),"page":.number(1),
                                        "location":.string(location),"threshold":limit]))
    }

    /// Bind typed parameters exactly once. The nonce never reaches the service.
    func prepare(_ action: ComponentJSON) -> (action: ComponentJSON, row: ComponentJSON)? {
        guard let keys = ShopNativeAccess.inputs[name], name == action.fieldID,
              ProjectNativeAction.matches(action,keys:keys) else { return nil }
        let refs = Dictionary(uniqueKeysWithValues:keys.map { ($0,ComponentJSON.string("$row." + $0)) })
        return (action.updating("input",.object(refs)),input.updating("_selection",.string(UUID().uuidString)))
    }
}

struct ShopNativeSelection {
    let read: ShopNativeRead
    let result: ComponentJSON
    let rows: [ComponentJSON]
    var ready: Bool { ["ok","partial","empty"].contains(result.text("status")) }

    init?(_ form: ComponentActionForm, shop: String) {
        guard let name = form.actionID, let submitted = form.submittedRow,
              form.submittedFields == form.fields, UUID(uuidString:submitted.text("_selection")) != nil,
              let read = ShopNativeRead(name,input:submitted.updating("_selection",nil)),
              submitted.text("resource") == shop, let result = form.result,
              result.text("source") == "Shopify", result.text("resource") == shop,
              result["page"] == submitted["page"],
              result["next"] == nil || (read.page < 10 && result["next"]?.intValue == read.page + 1),
              let rows = result["items"]?.arrayValue, rows.count <= 25,
              Set(rows.map(\.fieldID)).count == rows.count,
              ["ok","partial","empty","offline","rateLimited"].contains(result.text("status")),
              ["ok","partial"].contains(result.text("status")) || (rows.isEmpty && result["next"] == nil),
              name != "low" || (result["location"] == submitted["location"] && result["threshold"] == submitted["threshold"]),
              rows.allSatisfy({ Self.matches($0,read:read,result:result) }) else { return nil }
        self.read = read
        self.result = result
        self.rows = rows
    }

    private static func matches(_ row: ComponentJSON, read: ShopNativeRead, result: ComponentJSON) -> Bool {
        guard ShopNativeRead.validID(row.fieldID) else { return false }
        switch read.name {
        case "products": return true
        case "variants","inventory","low":
            guard ShopNativeRead.validID(row.text("item")), row["tracked"]?.boolValue != nil else { return false }
            if read.name == "inventory" { return row["id"] == row["item"] }
            if read.name == "variants" { return row["product"] == read.input["product"] }
            guard let available = row["available"]?.intValue, let threshold = read.input["threshold"]?.intValue
            else { return false }
            return row["location"] == read.input["location"] && row.flag("tracked") && available < threshold
        case "locations","levels":
            guard row["id"] == row["location"], row["active"]?.boolValue != nil else { return false }
            if read.name == "locations" { return true }
            guard row["item"] == read.input["item"], row["tracked"]?.boolValue != nil,
                  row["tracked"] == result["tracked"] else { return false }
            return row.flag("tracked") && row.flag("active") || (row["available"] == nil && row["onHand"] == nil)
        case "orders":
            let columns = ["id","number","amount","currency","payment","fulfillment","createdAt","updatedAt"]
            guard let values = row.objectValue, Set(values.keys).isSubset(of:columns) else { return false }
            return columns.allSatisfy { $0 == "payment" || values[$0] != nil }
        default: return false
        }
    }

    func turn(to page: Int) -> ShopNativeRead? {
        guard ready, page == read.page - 1 || page == result["next"]?.intValue else { return nil }
        return ShopNativeRead(read.name,input:read.input.updating("page",.number(Double(page))))
    }

    func open(_ row: ComponentJSON, threshold: String = "5") -> ShopNativeRead? {
        guard ready, rows.contains(row) else { return nil }
        let shop = read.input.text("resource")
        var input: [String:ComponentJSON] = ["resource":.string(shop),"page":.number(1)]
        switch read.name {
        case "products":
            input["product"] = row["id"]
            return ShopNativeRead("variants",input:.object(input))
        case "variants","inventory","low":
            input["item"] = row["item"]
            return ShopNativeRead("levels",input:.object(input))
        case "locations","levels":
            guard row.flag("active") else { return nil }
            return .low(shop:shop,location:row.fieldID,threshold:threshold)
        default: return nil
        }
    }
}
