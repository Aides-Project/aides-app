import Foundation
import AidesCore

/// Project only fixed fields. Shopify's numeric order number can repeat even
/// inside a single shop, so only the order GID is a valid identity.
struct ShopOrderPage {
    let items: [CJ]
    let after: String?
    let ids: Set<String>
    let oldest: Date

    static let financial: Set<String> = ["AUTHORIZED","EXPIRED","PAID","PARTIALLY_PAID",
        "PARTIALLY_REFUNDED","PENDING","REFUNDED","VOIDED"]
    static let fulfillment: Set<String> = ["FULFILLED","FULFILLMENT_NOT_REQUIRED","IN_PROGRESS",
        "ON_HOLD","OPEN","PARTIALLY_FULFILLED","PENDING_FULFILLMENT","REQUEST_DECLINED",
        "RESTOCKED","SCHEDULED","UNFULFILLED"]

    private static func instant(_ text: String) throws -> Date {
        guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/) != nil,
              let date = try? Date(text, strategy: .iso8601), date.ISO8601Format() == text
        else { throw ComponentAdapterError.invalid }
        return date
    }

    init(_ data: CJ, scope: ShopOrderScope, before: Date) throws {
        guard data["shop"]?["myshopifyDomain"] == .string(scope.shop)
        else { throw ComponentAdapterError.denied }
        guard let orders = data["orders"], let nodes = orders["nodes"]?.arrayValue,
              nodes.count <= ShopOrderScope.pageSize, let info = orders["pageInfo"],
              let more = info["hasNextPage"]?.boolValue, let cursor = info["endCursor"]
        else { throw ComponentAdapterError.invalid }
        if nodes.isEmpty {
            guard !more, cursor == .null else { throw ComponentAdapterError.invalid }
        } else {
            guard let token = cursor.stringValue, token.utf8.count <= 2048,
                  token.wholeMatch(of: #/[A-Za-z0-9_+/-]+=*/#) != nil else { throw ComponentAdapterError.invalid }
        }
        after = more ? cursor.stringValue : nil

        var ids = Set<String>(), items = [CJ](), previous = before
        for row in nodes {
            guard let gid = row["id"]?.stringValue, gid.wholeMatch(of: #/gid://shopify/Order/[1-9][0-9]{0,19}/#) != nil,
                  let suffix = gid.split(separator: "/").last, UInt64(suffix) != nil,
                  let number = row["number"]?.intValue, (1...Int(Int32.max)).contains(number),
                  let created = row["createdAt"]?.stringValue, let updated = row["updatedAt"]?.stringValue,
                  let money = row["currentTotalPriceSet"]?["shopMoney"],
                  let amount = money["amount"]?.stringValue,
                  amount.wholeMatch(of: /-?(?:0|[1-9][0-9]{0,23})(?:\.[0-9]{1,12})?/) != nil,
                  let currency = money["currencyCode"]?.stringValue, currency.wholeMatch(of: /[A-Z]{3}/) != nil,
                  let payment = row["displayFinancialStatus"],
                  let fulfillment = row["displayFulfillmentStatus"]?.stringValue,
                  Self.fulfillment.contains(fulfillment) else { throw ComponentAdapterError.invalid }

            let id = String(suffix), timestamp = try Self.instant(created)
            guard scope.from <= timestamp, timestamp < scope.to,
                  timestamp <= previous, try Self.instant(updated) >= timestamp, ids.insert(id).inserted
            else { throw ComponentAdapterError.invalid }
            previous = timestamp
            var result: [String:CJ] = [
                "id":.string(id), "number":.int(number), "createdAt":.string(created), "updatedAt":.string(updated),
                "amount":.string(amount), "currency":.string(currency), "fulfillment":.string(fulfillment),
                "url":.string("https://" + scope.shop + "/admin/orders/" + id)
            ]
            // This field is nullable. Null must never turn into a payment status.
            if payment != .null {
                guard let code = payment.stringValue, Self.financial.contains(code)
                else { throw ComponentAdapterError.invalid }
                result["payment"] = .string(code)
            }
            items.append(.object(result))
        }
        self.ids = ids
        self.items = items
        oldest = previous
    }
}
