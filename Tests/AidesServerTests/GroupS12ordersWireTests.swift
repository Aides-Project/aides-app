import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor OrderReplay {
    var calls = 0
    var revoked = false
    func sent(revoke: Bool = false) { calls += 1; revoked = revoke }
    func check() throws { if revoked { throw ComponentAdapterError.denied } }

    static func isAccess(_ command: ServiceCommand) -> Bool {
        guard case let .graphql(document, _) = command else { return false }
        return document.description.hasPrefix("query OrderAccess")
    }

    static func access(_ handles: [String] = ["read_orders"], status: Int = 200, cost: CJ? = nil) throws -> ServiceResponse {
        var root = ["data": OrderFixture.installation(handles)]
        if let cost { root["extensions"] = .object(["cost":cost]) }
        return ServiceResponse(status:status, headers:["content-type":"application/json"],
                               body:try JSONEncoder().encode(CJ.object(root)))
    }

    static func reply(_ nodes: [CJ] = [], more: Bool = false, cursor: String = "YQ==",
                      shop: String = OrderFixture.shop, status: Int = 200, error: String? = nil,
                      cost: CJ? = nil, handles: [String] = ["read_orders"]) throws -> ServiceResponse {
        var data = try #require(OrderFixture.data(nodes,store:shop,more:more,cursor:cursor).objectValue)
        data["currentAppInstallation"] = OrderFixture.installation(handles)["currentAppInstallation"]
        var root = ["data":CJ.object(data)]
        if let error {
            root["errors"] = .array([.object(["message":.string("private"),"extensions":.object(["code":.string(error)])])])
        }
        if let cost { root["extensions"] = .object(["cost":cost]) }
        return ServiceResponse(status:status, headers:["content-type":"application/json","retry-after":"20"],
                               body:try JSONEncoder().encode(CJ.object(root)))
    }
}

struct GroupS12ordersWireTests {
    typealias F = OrderFixture

    @Test func reviewedWireRefusesWrongUserMutationsAndFractionalNumbers() async throws {
        let domain = F.shop
        let endpoint = try ServiceEndpoint(bound:"https://" + domain,privateNetwork:false)
        var uri = try endpoint.url(segments:GroupHTTP.shopPath)
        var headers = [String:String]()
        func account(_ subject: String) throws -> HostAccount {
            try HostAccount.decode(.object([
                "id":.id(UUID()),"generation":.id(UUID()),"workspace":.id(UUID()),"owner":.id(UUID()),
                "installation":.id(UUID()),"entry":.string("shopify"),"declaration":.string("shopify"),
                "origin":.string("https://shopify.invalid"),"method":.string("oauth"),
                "name":.string("Fixture"),"subject":.string(subject),"privateNetwork":.bool(false),
                "endpoint":.string("https://" + domain),"permissions":.array([.string("orders")])
            ]))
        }
        #expect(throws: ComponentAdapterError.denied) {
            try ServiceCredentials.apply("fixture",account:account("other.myshopify.com:9"),endpoint:endpoint,
                                         url:&uri,headers:&headers,method:"POST")
        }
        try ServiceCredentials.apply("fixture",account:account(domain + ":9"),endpoint:endpoint,
                                     url:&uri,headers:&headers,method:"POST")
        #expect(headers == ["X-Shopify-Access-Token":"fixture"])
        #expect(uri.absoluteString == "https://demo.myshopify.com/admin/api/2026-10/graphql.json")
        let mutation = ServiceCommand.graphql("mutation { inventoryAdjustQuantities { userErrors { message } } }",
                                              variables:.object([:]))
        #expect(throws: ComponentAdapterError.denied) {
            try mutation.prepare(on:endpoint,path:GroupHTTP.shopPath,action:"read",headers:[:],profile:"shopify")
        }
        let api = ShopOrderAPI(scope:try F.scope(),budget:ShopBudget(),check:{}) { command,_ in
            if OrderReplay.isAccess(command) { return try OrderReplay.access() }
            let response = try OrderReplay.reply([F.node()])
            let raw = String(decoding:response.body,as:UTF8.self).replacingOccurrences(of:"1001",with:"1001.000000000000000001")
            return ServiceResponse(status:200,headers:response.headers,body:Data(raw.utf8))
        }
        await #expect(throws: ComponentAdapterError.invalid) { try await api.read() }
    }

    @Test func fixedReadAndServerCursorOnly() async throws {
        let scope = try F.scope(["page":.int(2)])
        let replay = OrderReplay()
        let api = ShopOrderAPI(scope:scope, budget:ShopBudget(), check:{}) { command,path in
            await replay.sent()
            #expect(path == ["admin","api","2026-10","graphql.json"])
            let endpoint = try ServiceEndpoint(bound:"https://" + scope.shop,privateNetwork:false)
            let plan = try command.prepare(on:endpoint,path:path,action:"read",headers:[:],profile:"shopify")
            #expect(!plan.mutating && plan.method == "POST")
            let payload = try ComponentJSONDocument.decode(#require(plan.body),path:"orders")
            let query = try #require(payload["query"]?.stringValue)
            for field in ["customer","email","address","phone","mutation","note","shipping","tags","name","transactions"] {
                #expect(!query.lowercased().contains(field))
            }
            #expect(query.contains("currentAppInstallation { accessScopes { handle } }"))
            let call = await replay.calls
            if call % 2 == 1 {
                #expect(OrderReplay.isAccess(command))
                #expect(!query.contains("orders(") && payload["variables"] == .object([:]))
                return try OrderReplay.access()
            }
            #expect(query.contains("currentTotalPriceSet") && query.contains("sortKey:CREATED_AT"))
            let second = call == 4
            #expect(payload["variables"] == .object(["first":.int(25),"filter":.string(scope.filter),
                                                     "after":second ? .string("YQ==") : .null]))
            return try OrderReplay.reply([F.node(second ? "124" : "123")], more:true, cursor:second ? "Yg==" : "YQ==")
        }
        let result = try await api.read()
        #expect(result["items"]?.list.count == 1 && result["items"]?.list.first?["id"] == .string("124"))
        #expect(result["status"] == .string("partial") && result["next"] == .int(3))
        #expect(await replay.calls == 4)
    }

    @Test func rejectRepeatedPagesLateRevocationAndCrossStore() async throws {
        let scope = try F.scope(["page":.int(2)])
        for mode in ["duplicate","cursor","revoke","crossShop","end"] {
            let replay = OrderReplay()
            let api = ShopOrderAPI(scope:scope,budget:ShopBudget(),check:{ try await replay.check() }) { command,_ in
                if OrderReplay.isAccess(command) { return try OrderReplay.access() }
                await replay.sent(revoke:mode == "revoke")
                if await replay.calls == 1 { return try OrderReplay.reply([F.node()],more:mode != "end") }
                return try OrderReplay.reply([F.node(mode == "duplicate" ? "123" : "124")],
                    more:true,cursor:mode == "cursor" ? "YQ==" : "Yg==",
                    shop:mode == "crossShop" ? "other.myshopify.com" : F.shop)
            }
            if mode == "cursor" {
                await #expect(throws: ServiceTransportError.pagination) { try await api.read() }
            } else {
                let failure: ComponentAdapterError = ["revoke","crossShop"].contains(mode) ? .denied : .conflict
                await #expect(throws: failure) { try await api.read() }
            }
            #expect(await replay.calls == (["revoke","end"].contains(mode) ? 1 : 2))
        }
    }

    @Test func failClosedOnPartialErrorsAndRateLimitAcrossRequests() async throws {
        let scope = try F.scope()
        for code in ["ACCESS_DENIED","INTERNAL_SERVER_ERROR"] {
            let api = ShopOrderAPI(scope:scope,budget:ShopBudget(),check:{}) { command,_ in
                if OrderReplay.isAccess(command) { return try OrderReplay.access() }
                return try OrderReplay.reply([F.node()],error:code)
            }
            let expected: ComponentAdapterError = code == "ACCESS_DENIED" ? .denied : .failed
            await #expect(throws: expected) { try await api.read() }
        }
        for status in [200,429,503] {
            let replay = OrderReplay()
            let api = ShopOrderAPI(scope:scope,budget:ShopBudget(),check:{}) { command,_ in
                if OrderReplay.isAccess(command) { return try OrderReplay.access() }
                await replay.sent()
                return try OrderReplay.reply([F.node()],status:status,error:"THROTTLED",
                    cost:.object(["requestedQueryCost":.int(90),"throttleStatus":.object([
                        "currentlyAvailable":.int(0),"restoreRate":.int(3)])]))
            }
            let result = try await api.read()
            #expect(result["status"] == .string("rateLimited") && result["items"] == .array([]))
            #expect(result["retryAfter"] == .int(status == 200 ? 30 : 20))
            let repeated = try await api.read()
            #expect(repeated["status"] == .string("rateLimited"))
            #expect(await replay.calls == 1)
        }
    }

    @Test func timeoutDisconnectEmptyAndMissingStatus() async throws {
        let scope = try F.scope()
        let replay = OrderReplay()
        let api = ShopOrderAPI(scope:scope,budget:ShopBudget(),check:{}) { command,_ in
            if OrderReplay.isAccess(command) { return try OrderReplay.access() }
            await replay.sent()
            switch await replay.calls {
            case 1: throw ServiceTransportError.timeout
            case 2: throw ServiceTransportError.connection
            case 3: return try OrderReplay.reply()
            case 4: return try OrderReplay.reply([F.node("123",["displayFinancialStatus":.null])])
            default: return try OrderReplay.reply([F.node()])
            }
        }
        for status in ["offline","offline","empty","partial","ok"] {
            let result = try await api.read()
            #expect(result["status"] == .string(status))
            if !["partial","ok"].contains(status) { #expect(result["items"] == .array([])) }
        }
    }
}

extension GroupS12ordersWireTests {
    @Test func noProtectedRequestWhenScopeMissingAmbiguousOrExpired() async throws {
        let scope = try F.scope(scopes:["products","orders"])
        for mode in ["revoked","expired","extra","duplicate","partial","local","crossShop"] {
            let replay = OrderReplay()
            let api = ShopOrderAPI(scope:scope,budget:ShopBudget(),check:{ try await replay.check() }) { command,_ in
                await replay.sent(revoke:mode == "local")
                #expect(OrderReplay.isAccess(command))
                switch mode {
                case "revoked": return try OrderReplay.access(["read_products"])
                case "expired": return try OrderReplay.access(["read_orders","read_products"],status:401)
                case "extra": return try OrderReplay.access(["read_orders","read_products","read_all_orders"])
                case "duplicate": return try OrderReplay.access(["read_orders","read_orders"])
                case "partial": return try OrderReplay.reply(error:"ACCESS_DENIED",handles:["read_orders","read_products"])
                case "crossShop": return try OrderReplay.reply(shop:"other.myshopify.com",handles:["read_orders","read_products"])
                default: return try OrderReplay.access(["read_orders","read_products"])
                }
            }
            await #expect(throws: ComponentAdapterError.denied) { try await api.read() }
            #expect(await replay.calls == 1)
        }
    }

    @Test func discardRacedOrderPageAndRecheckEveryPage() async throws {
        let scope = try F.scope(["page":.int(2)])
        for revokeAt in [2,3,4] {
            let replay = OrderReplay()
            let api = ShopOrderAPI(scope:scope,budget:ShopBudget(),check:{}) { command,_ in
                await replay.sent()
                let call = await replay.calls
                let grants = call == revokeAt ? [] : ["read_orders"]
                #expect(OrderReplay.isAccess(command) == (call % 2 == 1))
                if OrderReplay.isAccess(command) { return try OrderReplay.access(grants) }
                return try OrderReplay.reply([F.node(String(call))],more:call == 2,handles:grants)
            }
            await #expect(throws: ComponentAdapterError.denied) { try await api.read() }
            #expect(await replay.calls == revokeAt)
        }
    }

    @Test func sharedCostBudgetCanStopAfterProofWithoutReadingOrders() async throws {
        let scope = try F.scope()
        let budget = ShopBudget(), replay = OrderReplay()
        let api = ShopOrderAPI(scope:scope,budget:budget,check:{}) { command,_ in
            await replay.sent()
            #expect(OrderReplay.isAccess(command))
            return try OrderReplay.access(cost:.object(["requestedQueryCost":.int(5),
                "throttleStatus":.object(["currentlyAvailable":.int(0),"restoreRate":.int(1)])]))
        }
        let result = try await api.read()
        #expect(result["status"] == .string("rateLimited") && result["items"] == .array([]))
        await #expect(throws: ShopBackoff.self) {
            try await budget.fetch(shop:scope.shop) {
                await replay.sent()
                return try OrderReplay.access()
            }
        }
        #expect(await replay.calls == 1)
    }
}
