import AidesCore
import Foundation

enum GroupS12orders: ServiceAdapter {
    static let routes = [ShopOrderScope.route]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        try session.route.requirePurposes(request.purposeGrant)
        let account = try session.principal(), endpoint = try session.endpoint()
        guard request.profile == "shopify", request.operation["id"] == .string("orders"),
              request.operation["connection"] == .string("shopify"), request.localModel == nil,
              request.binding.entry == "shopify", request.binding.component == account.installation.uuidString,
              request.conditional == nil, session.route.operation == "orders", session.route.scopes == ["orders"],
              account.origin == ShopOrderScope.route.origin, account.method == "oauth",
              account.entry == "shopify", account.declaration == "shopify", !account.expired,
              !account.privateNetwork, account.endpoint == (try endpoint.url().absoluteString)
        else { throw ComponentAdapterError.denied }
        let scope = try ShopOrderScope(input: request.input, selector: request.selector, settings: request.settings,
            caller: request.caller, grant: request.purposeGrant, endpoint: endpoint,
            subject: account.subject, scopes: account.scopes)
        let api = ShopOrderAPI(scope: scope, budget: .shared, check: {
            try await session.check()
            try session.route.requirePurposes(request.purposeGrant)
            try ShopOrderScope.review(ReviewedRelay.installed, shop: scope.shop, scopes: account.scopes)
        }, send: { command, path in
            try await session.send(command, path: path, limit: 256 << 10)
        })
        return try await api.read()
    }
}

struct ShopOrderAPI: Sendable {
    let scope: ShopOrderScope
    let budget: ShopBudget
    let check: @Sendable () async throws -> Void
    let send: @Sendable (ServiceCommand, [String]) async throws -> ServiceResponse

    /// Query the installation without requesting any protected rows. Repeat
    /// the proof in the page response to discard a raced change of grants.
    private static let access = ServiceCommand.graphql("""
        query OrderAccess {
          shop { myshopifyDomain }
          currentAppInstallation { accessScopes { handle } }
        }
        """, variables: .object([:]))

    private func checkedFetch(_ command: ServiceCommand) async throws -> CJ {
        try await check()
        let data = try await budget.fetch(shop: scope.shop) {
            try await send(command, GroupHTTP.shopPath)
        }
        try await check()
        try scope.requireInstallation(data)
        return data
    }

    private func command(after: String?) -> ServiceCommand {
        .graphql("""
            query RecentOrders($first:Int!, $filter:String!, $after:String) {
              shop { myshopifyDomain }
              currentAppInstallation { accessScopes { handle } }
              orders(first:$first, query:$filter, after:$after, sortKey:CREATED_AT, reverse:true) {
                nodes {
                  id number createdAt updatedAt displayFinancialStatus displayFulfillmentStatus
                  currentTotalPriceSet { shopMoney { amount currencyCode } }
                }
                pageInfo { hasNextPage endCursor }
              }
            }
            """, variables: .object(["first":.int(ShopOrderScope.pageSize),"filter":.string(scope.filter),
                                    "after":after.map(CJ.string) ?? .null]))
    }

    private func result(_ status: String, items: [CJ] = [], next: Int? = nil, retry: Int? = nil) -> CJ {
        var output: [String:CJ] = ["source":.string("Shopify"),"resource":.string(scope.shop),
            "status":.string(status),"from":.string(scope.from.ISO8601Format()),
            "to":.string(scope.to.ISO8601Format()),"page":.int(scope.page),"items":.array(items)]
        output["next"] = next.map(CJ.int)
        output["retryAfter"] = retry.map(CJ.int)
        return .object(output)
    }

    func read() async throws -> CJ {
        var after: String?, ids = Set<String>(), before = scope.to
        let base = try ServiceEndpoint(bound: "https://" + scope.shop, privateNetwork: false)
        var pages = try ServicePagination(initial: base.url(segments: GroupHTTP.shopPath),
                                          maxPages: ShopOrderScope.maximumPages + 1)
        let started = ContinuousClock.now
        do {
            for page in 1...scope.page {
                guard ContinuousClock.now - started < .seconds(45) else { throw ServiceTransportError.timeout }
                _ = try await checkedFetch(Self.access)
                guard ContinuousClock.now - started < .seconds(45) else { throw ServiceTransportError.timeout }
                let data = try await checkedFetch(command(after: after))
                let parsed = try ShopOrderPage(data, scope: scope, before: before)
                guard ids.isDisjoint(with: parsed.ids), page == 1 || !parsed.items.isEmpty
                else { throw ComponentAdapterError.conflict }
                ids.formUnion(parsed.ids)
                before = parsed.oldest
                after = parsed.after
                if let after { try pages.advance(cursor: after) }
                if page == scope.page {
                    let partial = page > 1 || after != nil || parsed.items.contains { $0["payment"] == nil }
                    let status = parsed.items.isEmpty ? "empty" : (partial ? "partial" : "ok")
                    let next = after != nil && page < ShopOrderScope.maximumPages ? page + 1 : nil
                    return result(status, items: parsed.items, next: next)
                }
                guard after != nil else { throw ComponentAdapterError.conflict }
            }
            throw ComponentAdapterError.invalid
        } catch let delay as ShopBackoff {
            try await check()
            return result("rateLimited", retry: delay.seconds)
        } catch let error as ServiceTransportError where [.timeout,.connection].contains(error) {
            try await check()
            return result("offline")
        }
    }
}
