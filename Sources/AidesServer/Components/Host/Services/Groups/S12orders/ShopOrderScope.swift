import AidesCore
import Foundation

/// An orders grant is independent of the product, location and inventory
/// routes. Only a currently reviewed online OAuth registration may use it.
struct ShopOrderScope: Sendable {
    static let route = ServiceRoute(profile: "shopify", operation: "orders", action: "read",
        origin: "https://shopify.invalid", endpoint: .bound, methods: ["oauth"], scopes: ["orders"],
        callers: ["view"], inputs: ["resource", "days", "page"], uses: [.display])
    static let maximumPages = 10
    static let pageSize = 25
    let shop: String
    private let expectedHandles: Set<String>
    let page: Int
    let from: Date
    let to: Date

    static func review(_ approvals: [ReviewedRelay], shop: String, scopes: Set<String> = ["orders"], now: Date = .now) throws {
        let rows = approvals.filter { $0.product == .shopify }
        guard rows.count == 1, let row = rows.first, row.current(at: now),
              row.endpoint == "https://" + shop, row.scopeMap["orders"] == "read_orders",
              scopes.isSubset(of: row.scopeMap.keys),
              row.scopeMap.allSatisfy({ ShopRead.grants[$0.key] == $0.value })
        else { throw ComponentAdapterError.denied }
        // ReviewedRelay.current rejects read_orders without protectedOrdersReviewed
        // and rejects read_all_orders even when the protected-data review passed.
    }

    init(input: CJ, selector: String?, settings: CJ, caller: String, grant: DataPurposeGrant?,
         endpoint: ServiceEndpoint, subject: String, scopes: Set<String>, now: Date = .now) throws {
        try Self.route.requirePurposes(grant)
        let shop = endpoint.authority
        guard GroupHTTP.shop(endpoint), try endpoint.url().absoluteString == "https://" + shop,
              caller == "view", grant?.allowed == [.display],
              scopes.contains("orders"), scopes.isSubset(of: ShopRead.grants.keys),
              subject.utf8.starts(with: (shop + ":").utf8),
              subject.dropFirst(shop.count + 1).wholeMatch(of: /[1-9][0-9]{0,18}/) != nil,
              selector == shop, input["resource"] == .string(shop),
              settings["resources"]?.strings.contains(shop) == true,
              settings["resourcePurposes"] == nil ||
                settings["resourcePurposes"]?[shop]?.strings.contains("display") == true
        else { throw ComponentAdapterError.denied }
        guard let fields = input.objectValue, Self.route.inputs.isSuperset(of: fields.keys),
              let days = (input["days"] ?? .int(60)).intValue, (1...60).contains(days),
              let page = (input["page"] ?? .int(1)).intValue, (1...Self.maximumPages).contains(page)
        else { throw ComponentAdapterError.invalid }
        self.shop = shop
        expectedHandles = Set(scopes.compactMap { ShopRead.grants[$0] })
        self.page = page
        // Shopify search uses seconds. Round inward so neither end widens
        // the requested time window, even around a DST change.
        let seconds = now.timeIntervalSince1970
        from = Date(timeIntervalSince1970: seconds.rounded(.up) - Double(days * 86_400))
        to = Date(timeIntervalSince1970: seconds.rounded(.down))
    }

    /// A grant is live only if the installation still matches the exact
    /// online user's selection. Never infer read access from a write scope.
    func requireInstallation(_ data: CJ) throws {
        guard data["shop"]?["myshopifyDomain"] == .string(shop),
              let rows = data["currentAppInstallation"]?["accessScopes"]?.arrayValue,
              rows.count == expectedHandles.count, expectedHandles.contains("read_orders")
        else { throw ComponentAdapterError.denied }
        var remaining = expectedHandles
        for row in rows {
            guard let handle = row["handle"]?.stringValue, remaining.remove(handle) != nil
            else { throw ComponentAdapterError.denied }
        }
    }

    var filter: String {
        "created_at:>='\(from.ISO8601Format())' AND created_at:<'\(to.ISO8601Format())'"
    }
}
