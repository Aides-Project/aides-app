import AidesCore
import Foundation

enum GroupS12: ServiceAdapter {
    static let routes = ShopRead.Kind.allCases.map(\.route)

    static func authorize(_ route: ServiceRoute, grant: DataPurposeGrant?, localModel: Bool?) throws {
        try route.requirePurposes(grant)
        guard localModel == nil, grant?.allowed == [.display] else { throw ComponentAdapterError.denied }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, route = session.route
        try authorize(route, grant:request.purposeGrant, localModel:request.localModel)
        let account = try session.principal(), endpoint = try session.endpoint()
        guard request.conditional == nil, request.profile == "shopify", request.binding.entry == "shopify",
              request.operation["connection"] == .string("shopify"),
              account.installation.uuidString == request.binding.component,
              account.declaration == "shopify", account.entry == "shopify",
              account.method == "oauth", !account.privateNetwork, !account.expired,
              account.origin == ReviewedRelay.Product.shopify.origin,
              let review = OAuthCoordinator.current.profile(origin:account.origin, declaration:"shopify")?.ecosystem,
              review.current, review.family == .relay, review.component == "shopify",
              review.endpoint == account.endpoint, review.endpoint == "https://" + endpoint.authority
        else { throw ComponentAdapterError.denied }
        let read = try ShopRead(operation:route.operation, caller:request.caller, input:request.input,
            selector:request.selector, settings:request.settings, endpoint:endpoint,
            subject:account.subject, scopes:account.scopes, scopeMap:review.scopeMap)
        return try await read.load(endpoint:endpoint, budget:ShopBudget.shared, check: {
            try await session.check()
            try authorize(route, grant:request.purposeGrant, localModel:request.localModel)
            guard review.current else { throw ComponentAdapterError.denied }
        }) { command in
            try await session.send(command, path:GroupHTTP.shopPath, limit:512 << 10)
        }
    }
}

extension ShopRead {
    func load(endpoint: ServiceEndpoint, budget: ShopBudget,
              check: @Sendable () async throws -> Void,
              send: @Sendable (ServiceCommand) async throws -> ServiceResponse) async throws -> CJ {
        guard GroupHTTP.shop(endpoint), endpoint.authority == shop else { throw ComponentAdapterError.denied }
        let url = try endpoint.url(segments:GroupHTTP.shopPath)
        var pages = ServicePagination(initial:url, maxPages:Self.maxPages + 1)
        var result: [String:CJ] = ["source":.string("Shopify"), "resource":.string(shop),
            "page":.int(page), "items":.array([]), "unknown":.int(0), "untracked":.int(0), "checked":.int(0)]
        if kind == .low {
            result["location"] = selectedID.map(CJ.string)
            result["threshold"] = .int(threshold)
        }
        var catalog = ShopCatalog(read:self), cursor: String?
        let started = ContinuousClock.now
        do {
            for index in 1...page {
                guard ContinuousClock.now - started < .seconds(45) else { throw ServiceTransportError.timeout }
                try await check()
                let request = command(after:cursor)
                let data = try await budget.fetch(shop:shop) { try await send(request) }
                try await check()
                let connection = try catalog.connection(data)
                guard let nodes = connection["nodes"]?.arrayValue, nodes.count <= Self.size,
                      let more = connection["pageInfo"]?["hasNextPage"]?.boolValue else { throw ComponentAdapterError.invalid }
                let items = try nodes.compactMap { try catalog.project($0) }
                if more {
                    guard !nodes.isEmpty, let token = connection["pageInfo"]?["endCursor"]?.stringValue,
                          token.wholeMatch(of: #/[a-zA-Z0-9_+/=-]{1,2048}/#) != nil
                    else { throw ComponentAdapterError.invalid }
                    try pages.advance(cursor:token)
                    cursor = token
                } else if index < page { throw ComponentAdapterError.conflict }
                if index == page {
                    if more && page < Self.maxPages { result["next"] = .int(page + 1) }
                    let partial = more || page > 1 || catalog.unknown > 0
                    result["status"] = .string(partial ? "partial" : items.isEmpty ? "empty" : "ok")
                    result["items"] = .array(items)
                    result["checked"] = .int(nodes.count)
                    result["unknown"] = .int(catalog.unknown)
                    result["untracked"] = .int(catalog.untracked)
                    result["warehouse"] = catalog.warehouse.map(CJ.string)
                    result["tracked"] = catalog.parentTracked.map(CJ.bool)
                }
            }
        } catch let retry as ShopBackoff {
            result["status"] = .string("rateLimited")
            result["retryAfter"] = .int(retry.seconds)
        } catch let failure as ServiceTransportError where [.timeout,.connection].contains(failure) {
            result["status"] = .string("offline")
        }
        try Task.checkCancellation()
        try await check()
        result["asOf"] = .string(Date.now.ISO8601Format())
        guard try JSONEncoder().encode(result).count <= 32_000 else { throw ComponentAdapterError.limit }
        return .object(result)
    }
}
