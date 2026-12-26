import AidesCore
import Foundation

/// A shop is an OAuth resource. The domain can narrow a reviewed account's
/// endpoint, but it can never become a component-supplied network destination.
struct ShopRead: Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case products, variants, inventory, locations, levels, low

        var route: ServiceRoute {
            var fields: Set<String> = ["resource", "page"]
            let scopes: Set<String>
            switch self {
            case .products: scopes = ["products"]
            case .variants: scopes = ["products"]; fields.insert("product")
            case .inventory, .locations: scopes = ["inventory"]
            case .levels: scopes = ["inventory"]; fields.insert("item")
            case .low: scopes = ["products", "inventory"]; fields.formUnion(["location", "threshold"])
            }
            return ServiceRoute(profile: "shopify", operation: rawValue, action: "read",
                origin: ReviewedRelay.Product.shopify.origin, endpoint: .bound, methods: ["oauth"],
                scopes: scopes, callers: self == .low ? ["view", "widget"] : ["view"],
                inputs: fields, uses: [.display])
        }
    }

    static let grants = ["products": "read_products", "inventory": "read_inventory",
                         "locations": "read_locations", "orders": "read_orders"]
    static let maxPages = 10
    static let size = 25

    let kind: Kind
    let shop: String
    let page: Int
    let selectedID: String?
    let threshold: Int

    static func numericID(_ value: String?) throws -> String {
        guard let value, value.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil, UInt64(value) != nil
        else { throw ComponentAdapterError.invalid }
        return value
    }

    init(operation: String, caller: String, input: CJ, selector: String?, settings: CJ,
         endpoint: ServiceEndpoint, subject: String, scopes: Set<String>, scopeMap: [String:String]) throws {
        guard let operation = Kind(rawValue: operation), let resource = selector,
              input["resource"] == .string(resource), settings["resources"]?.strings.contains(resource) == true,
              settings["resourcePurposes"] == nil ||
                  settings["resourcePurposes"]?[resource]?.strings.contains("display") == true,
              GroupHTTP.shop(endpoint), endpoint.authority == resource,
              subject.utf8.starts(with: (resource + ":").utf8),
              String(subject.dropFirst(resource.count + 1)).wholeMatch(of: /[1-9][0-9]{0,18}/) != nil,
              operation.route.callers.contains(caller), operation.route.scopes.isSubset(of: scopes),
              scopes.isSubset(of: scopeMap.keys), scopeMap.allSatisfy({ Self.grants[$0.key] == $0.value }),
              let fields = input.objectValue, operation.route.inputs.isSuperset(of: fields.keys)
        else { throw ComponentAdapterError.denied }
        guard let number = (input["page"] ?? .int(1)).intValue, (1...Self.maxPages).contains(number),
              let limit = (input["threshold"] ?? .int(5)).intValue, (-999999...999999).contains(limit)
        else { throw ComponentAdapterError.invalid }
        switch operation {
        case .variants: selectedID = try Self.numericID(input["product"]?.stringValue)
        case .levels: selectedID = try Self.numericID(input["item"]?.stringValue)
        case .low: selectedID = try Self.numericID(input["location"]?.stringValue)
        default: selectedID = nil
        }
        kind = operation
        shop = resource
        page = number
        threshold = limit
    }
}
