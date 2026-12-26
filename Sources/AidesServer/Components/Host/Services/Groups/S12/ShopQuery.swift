import AidesCore
import Foundation

extension ShopRead.Kind {
    // No free-form filter or cursor may cross the component boundary.
    var document: StaticString {
        switch self {
        case .products:
            """
            query($first:Int!,$after:String){
              shop{myshopifyDomain}
              rows:products(first:$first,after:$after){
                nodes{id title status updatedAt} pageInfo{hasNextPage endCursor}
              }
            }
            """
        case .variants:
            """
            query($id:ID!,$first:Int!,$after:String){
              shop{myshopifyDomain}
              parent:product(id:$id){id
                rows:variants(first:$first,after:$after){
                  nodes{id displayName updatedAt product{id} inventoryItem{id sku tracked}}
                  pageInfo{hasNextPage endCursor}
                }
              }
            }
            """
        case .inventory:
            """
            query($first:Int!,$after:String){
              shop{myshopifyDomain}
              rows:inventoryItems(first:$first,after:$after){
                nodes{id sku tracked updatedAt} pageInfo{hasNextPage endCursor}
              }
            }
            """
        case .locations:
            """
            query($first:Int!,$after:String){
              shop{myshopifyDomain}
              rows:locations(first:$first,after:$after){
                nodes{id name isActive} pageInfo{hasNextPage endCursor}
              }
            }
            """
        case .levels:
            """
            query($id:ID!,$first:Int!,$after:String,$names:[String!]!){
              shop{myshopifyDomain}
              parent:inventoryItem(id:$id){id tracked
                rows:inventoryLevels(first:$first,after:$after){
                  nodes{location{id name isActive} isActive updatedAt quantities(names:$names){name quantity}}
                  pageInfo{hasNextPage endCursor}
                }
              }
            }
            """
        case .low:
            """
            query($id:ID!,$first:Int!,$after:String,$names:[String!]!){
              shop{myshopifyDomain}
              warehouse:location(id:$id){id name isActive}
              rows:productVariants(first:$first,after:$after){
                nodes{id displayName updatedAt product{id} inventoryItem{id sku tracked
                  inventoryLevel(locationId:$id){location{id} isActive updatedAt quantities(names:$names){name quantity}}
                }}
                pageInfo{hasNextPage endCursor}
              }
            }
            """
        }
    }
}

extension ShopRead {
    func command(after: String?) -> ServiceCommand {
        var variables: [String:CJ] = ["first":.int(Self.size), "after":after.map(CJ.string) ?? .null]
        if let selectedID {
            let type = kind == .low ? "Location" : kind == .levels ? "InventoryItem" : "Product"
            variables["id"] = .string("gid://shopify/" + type + "/" + selectedID)
        }
        if kind == .levels || kind == .low {
            variables["names"] = .array([.string("available"), .string("on_hand")])
        }
        return .graphql(kind.document, variables:.object(variables))
    }
}

struct ShopBackoff: Error, Equatable {
    let seconds: Int
}

/// Cost is shared across users on one shop. Store only a short-lived deadline,
/// never the response, individual user, credential, or cursor.
actor ShopBudget {
    static let shared = ShopBudget()
    private var deadlines = [String:ContinuousClock.Instant]()
    private var active = Set<String>()

    private static func wait(_ cost: CJ?) throws -> Int {
        guard let cost else { return 0 }
        guard let requested = cost["requestedQueryCost"]?.intValue, requested >= 0,
              let throttle = cost["throttleStatus"],
              case .number(let available) = throttle["currentlyAvailable"], available >= 0,
              case .number(let rate) = throttle["restoreRate"], rate > 0 else { throw ComponentAdapterError.invalid }
        guard requested <= 1000 else { throw ComponentAdapterError.limit }
        return Int(min(86400, max(0, (Double(requested) - available) / rate).rounded(.up)))
    }

    func fetch(shop: String, send: @Sendable () async throws -> ServiceResponse) async throws -> CJ {
        try Task.checkCancellation()
        let now = ContinuousClock.now
        deadlines = deadlines.filter { $0.value > now }
        if let expiry = deadlines[shop] {
            let parts = (expiry - now).components
            throw ShopBackoff(seconds: Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0))
        }
        guard active.insert(shop).inserted else { throw ShopBackoff(seconds: 1) }
        defer { active.remove(shop) }
        let response = try await send()
        try Task.checkCancellation()
        if [429,503].contains(response.status) {
            let delay = min(86400, max(1, response.retryAfter ?? 5))
            deadlines[shop] = .now + .seconds(delay)
            throw ShopBackoff(seconds: delay)
        }
        try response.requireSuccess()
        guard response.status == 200, OAuthStandardService.isJSON(response),
              let document = try? ComponentJSONDocument.decode(response.body, path:"shopify", maxDepth:18, unsignedNumberKeys:["number"]),
              document["error"] == nil else { throw ComponentAdapterError.invalid }
        let delay = try Self.wait(document["extensions"]?["cost"])
        if delay > 0 { deadlines[shop] = .now + .seconds(delay) }
        if let errors = document["errors"] {
            guard let rows = errors.arrayValue, !rows.isEmpty else { throw ComponentAdapterError.invalid }
            let codes = rows.compactMap { $0["extensions"]?["code"]?.stringValue }
            if codes.contains("ACCESS_DENIED") || codes.contains("SHOP_INACTIVE") { throw ComponentAdapterError.denied }
            if codes.contains("THROTTLED") {
                let retry = max(delay, min(86400, max(1, response.retryAfter ?? (delay > 0 ? delay : 5))))
                deadlines[shop] = .now + .seconds(retry)
                throw ShopBackoff(seconds: retry)
            }
            // Partial GraphQL data may be missing a location, product or quantity.
            throw ComponentAdapterError.failed
        }
        guard let data = document["data"], data["shop"]?["myshopifyDomain"] == .string(shop)
        else { throw ComponentAdapterError.denied }
        return data
    }
}
