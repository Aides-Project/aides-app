import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupShopNativeTests {
    typealias J = ComponentJSON
    let shop = "test-1.myshopify.com"
    let other = "test-2.myshopify.com"

    func submit(_ read: ShopNativeRead?, _ rows: [J], _ extra: [String:J] = [:]) throws -> ComponentActionForm {
        let request = try #require(read)
        let keys = try #require(ShopNativeAccess.inputs[request.name])
        let refs = Dictionary(uniqueKeysWithValues:keys.map { ($0,J.string("$state." + $0)) })
        let action = J.object(["id":.string(request.name),"operation":.string(request.name),"input":.object(refs)])
        let prepared = try #require(request.prepare(action))
        #expect(request.prepare(action.updating("operation",.string("write"))) == nil)
        #expect(request.prepare(action.updating("input",request.input)) == nil)
        var form = ComponentActionForm()
        let input = try form.begin(prepared.action,row:prepared.row,data:[:])
        #expect(input == request.input && input["_selection"] == nil)
        var result = J.object(["source":.string("Shopify"),"resource":.string(shop),"page":.number(Double(request.page)),
                               "status":.string("ok"),"items":.array(rows)])
        for (key,value) in extra { result = result.updating(key,value) }
        form.result = result
        return form
    }

    @Test func productVariantLevelLocationAndLow() throws {
        let product = J.object(["id":.string("18446744073709551615"),"title":.string("Tea")])
        let list = try submit(.first("products",shop:shop),[product],["status":.string("partial"),"next":.number(2)])
        let products = try #require(ShopNativeSelection(list,shop:shop))
        #expect(products.turn(to:0) == nil && products.turn(to:2)?.page == 2 && products.turn(to:3) == nil)
        #expect(products.open(product.updating("id",.string("1"))) == nil)
        let variant = J.object(["id":.string("2"),"product":.string(product.fieldID),"item":.string("3"),
                                "sku":.string("same"),"tracked":.bool(true)])
        let sibling = variant.updating("id",.string("4")).updating("item",.string("5"))
        let form = try submit(products.open(product),[variant,sibling])
        let variants = try #require(ShopNativeSelection(form,shop:shop))
        #expect(variants.open(variant)?.input.text("item") == "3")
        #expect(variants.open(sibling)?.input.text("item") == "5")
        let level = J.object(["id":.string("6"),"location":.string("6"),"item":.string("5"),
                             "available":.number(-1),"onHand":.number(4),"tracked":.bool(true),"active":.bool(true)])
        let next = level.updating("id",.string("7")).updating("location",.string("7")).updating("available",nil)
        let levelsForm = try submit(variants.open(sibling),[level,next],["tracked":.bool(true)])
        let levels = try #require(ShopNativeSelection(levelsForm,shop:shop))
        #expect(levels.rows[0]["available"] == .number(-1) && levels.rows[1]["available"] == nil)
        #expect(levels.open(next)?.input["location"] == .string("7"))
        let low = sibling.updating("location",.string("6")).updating("available",.number(-1))
        let info: [String:J] = ["threshold":.number(0),"location":.string("6"),"next":.number(2),"status":.string("partial")]
        let query = levels.open(level,threshold:"0")
        let filtered = try submit(query,[low],info)
        let result = try #require(ShopNativeSelection(filtered,shop:shop))
        #expect(result.turn(to:2)?.input["threshold"] == .number(0))
        #expect(result.open(low)?.input["item"] == .string("5"))
        for mismatch in [low.updating("available",.number(0)),low.updating("available",nil),
                         low.updating("tracked",.bool(false)),low.updating("location",.string("7"))] {
            let wrong = try submit(query,[mismatch],info)
            #expect(ShopNativeSelection(wrong,shop:shop) == nil)
        }
        let empty = try submit(query,[],info)
        #expect(ShopNativeSelection(empty,shop:shop)?.turn(to:2) != nil)
    }

    @Test func rejectsStalePagesAndForeignRows() throws {
        let row = J.object(["id":.string("1"),"location":.string("1"),"active":.bool(false)])
        let read = ShopNativeRead.first("locations",shop:shop)
        var form = try submit(read,[row])
        let selection = try #require(ShopNativeSelection(form,shop:shop))
        #expect(selection.open(row) == nil)
        #expect(ShopNativeSelection(form,shop:other) == nil)
        for mismatch in [["resource":J.string(other)],["next":.number(4)],["page":.number(2)],
                         ["source":.string("other")],["items":.array([row,row])]] {
            let wrong = try submit(read,[row],mismatch)
            #expect(ShopNativeSelection(wrong,shop:shop) == nil)
        }
        for status in ["offline","rateLimited"] {
            let failed = try submit(read,[],["status":.string(status)])
            #expect(ShopNativeSelection(failed,shop:shop)?.ready == false)
            let stale = try submit(read,[row],["status":.string(status)])
            #expect(ShopNativeSelection(stale,shop:shop) == nil)
        }
        form.fields = form.fields.updating("resource",.string(other))
        #expect(ShopNativeSelection(form,shop:shop) == nil)
        for invalid in ["","https://" + shop,shop + "/","x.y.myshopify.com","-x.myshopify.com",shop.uppercased()] {
            #expect(ShopNativeRead.first("products",shop:invalid) == nil)
        }
        for invalid in ["0","01","-1","18446744073709551616","$row.id","1.0"] {
            #expect(ShopNativeRead.low(shop:shop,location:invalid,threshold:"5") == nil)
        }
        for invalid in ["5.0","1000000","-1000000","05",""] {
            #expect(ShopNativeRead.low(shop:shop,location:"1",threshold:invalid) == nil)
        }
    }

    @Test func separateOrdersAndInventory() throws {
        for days in ["0","61","1.1","all"] { #expect(ShopNativeRead.first("orders",shop:shop,days:days) == nil) }
        let order = J.object(["id":.string("1"),"number":.number(42),"currency":.string("JPY"),"amount":.string("500"),
                              "createdAt":.string("2026-12-01"),"updatedAt":.string("2026-12-02"),"fulfillment":.string("FULFILLED")])
        let read = ShopNativeRead.first("orders",shop:shop)
        let form = try submit(read,[order],["status":.string("partial")])
        let result = try #require(ShopNativeSelection(form,shop:shop))
        #expect(result.read.input["days"] == .number(60) && result.rows[0]["payment"] == nil)
        #expect(result.open(order) == nil)
        let sensitive = try submit(read,[order.updating("customer",.string("hidden"))])
        #expect(ShopNativeSelection(sensitive,shop:shop) == nil)
        let inventory = J.object(["id":.string("7"),"item":.string("7"),"tracked":.bool(false)])
        let items = try submit(.first("inventory",shop:shop),[inventory])
        let item = try #require(ShopNativeSelection(items,shop:shop))
        let levels = try submit(item.open(inventory),[],["tracked":.bool(false),"status":.string("empty")])
        #expect(ShopNativeSelection(levels,shop:shop)?.result["tracked"] == .bool(false))
    }
}

extension GroupShopNativeTests {
    @Test func grantsFollowLiveOperationAndResource() {
        let id = J.string(UUID().uuidString)
        let names = J.array([.string("low"),.string("orders")])
        let binding = J.object(["kind":.string("view"),"enabled":.bool(true),"entry":.string("shopify"),
                                "connector":.string("link"),"area":.string("area"),"installation":.string("app"),
                                "connectorVersion":.number(1)])
        let link = J.object(["kind":.string("connector"),"id":.string("link"),"enabled":.bool(true),
                             "entry":.string("shopify"),"connection":id,"operations":names,"area":.string("area"),
                             "installation":.string("app"),"version":.number(1),"resources":.array([.string(shop)])])
        let account = J.object(["id":id,"entry":.string("shopify"),"declaration":.string("shopify"),
                                "origin":.string("https://shopify.invalid"),"method":.string("oauth"),
                                "installation":.string("app"),"serviceOperations":names])
        let low = J.object(["id":.string("low"),"connection":.string("shopify"),"resources":.array([.string("shop")]),
                            "availability":.array([.string("view"),.string("widget")]),
                            "execution":.object(["adapter":.string("host"),"version":.number(1),
                                "capability":.string("service"),"action":.string("read"),
                                "profile":.object(["id":.string("shopify")])])])
        let orders = low.updating("id",.string("orders"))
        let restricted = account.updating("serviceOperations",.array([.string("low")]))
        #expect(ShopNativeAccess.granted(orders,connector:link,account:account,binding:binding,shop:shop))
        #expect(!ShopNativeAccess.granted(orders,connector:link,account:restricted,binding:binding,shop:shop))
        #expect(ShopNativeAccess.granted(low,connector:link,account:restricted,binding:binding,shop:shop))
        let tile = binding.updating("kind",.string("widget"))
        #expect(!ShopNativeAccess.granted(low,connector:link,account:account,binding:tile,shop:shop))
        #expect(ShopNativeAccess.allowsSource(low,connector:link,account:account,binding:tile,shop:shop))
        #expect(!ShopNativeAccess.allowsSource(orders,connector:link,account:account,binding:tile,shop:shop))
        let changed = account.updating("id",.string(UUID().uuidString))
        #expect(!ShopNativeAccess.granted(low,connector:link,account:changed,binding:binding,shop:shop))
        for otherLink in [link.updating("resources",.array([.string(other)])),
                          link.updating("resources",.array([.string(shop),.string(other)])),
                          link.updating("version",.number(2)),link.updating("enabled",.bool(false)),
                          link.updating("availableOperations",.array([])),link.updating("area",.string("another")),
                          link.updating("dataPurposes",.array([.string("external")])),
                          link.updating("resourcePurposes",.object([other:.array([.string("display")])]))] {
            #expect(!ShopNativeAccess.granted(low,connector:otherLink,account:account,binding:binding,shop:shop))
        }
    }
}

extension GroupShopNativeTests {
    @MainActor final class Host {
        let area = UUID(), workspace = UUID()
        let shop = "test-1.myshopify.com"
        var account = UUID().uuidString
        var orders = true, active = true
        var calls = [String]()
        let keys = ShopNativeAccess.inputs.keys.sorted()

        var binding: J {
            .object(["id":.string("view"),"kind":.string("view"),"entry":.string("shopify"),"enabled":.bool(true),
                     "installation":.string("app"),"area":.string(area.uuidString),"connector":.string("link"),
                     "version":.number(1),"connectorVersion":.number(1)])
        }

        var catalog: J {
            let ops = keys.map { name in
                J.object(["id":.string(name),"connection":.string("shopify"),"resources":.array([.string("shop")]),
                          "availability":.array([.string("view")]),
                          "execution":.object(["adapter":.string("host"),"version":.number(1),"action":.string("read"),
                                               "capability":.string("service"),"profile":.object(["id":.string("shopify")])])])
            }
            let uses = Dictionary(uniqueKeysWithValues:keys.map { ($0,J.array([.string("display")])) })
            let definition = J.object(["operations":.array(ops),"purposeUses":.object(uses)])
            let package = J.object(["id":.string("app"),"generation":.string("one"),
                                    "manifest":.object(["id":.string("shopify")]),"connectors":.object(["shopify":definition])])
            let grant = J.object(["id":.string("link"),"kind":.string("connector"),"entry":.string("shopify"),
                                 "enabled":.bool(true),"installation":.string("app"),"area":.string(area.uuidString),
                                 "version":.number(1),"resources":.array([.string(shop)]),"connection":.string(account),
                                 "operations":.array(keys.map(J.string))])
            let permitted = keys.filter { orders || $0 != "orders" }
            let user = J.object(["id":.string(account),"entry":.string("shopify"),"installation":.string("app"),
                                "method":.string("oauth"),"origin":.string("https://shopify.invalid"),
                                "name":.string("Same display name"),"declaration":.string("shopify"),
                                "serviceOperations":.array(permitted.map(J.string))])
            return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(1),
                "installations":.array([package]),"bindings":.array([binding,grant]),"connections":.array([user]),
                "accountAccess":.object([account:.object(["status":.string(active ? "active":"disconnected")])])])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            if fields["action"] == .string("catalog") { return self.catalog }
            self.calls.append(fields["action"]?.stringValue ?? "")
            throw ServerError.invalidResponse
        }

        func page(automatic: Bool = false, location: String = "", extra: J? = nil) throws -> ComponentPage {
            let actions = keys.map { key in
                let refs = Dictionary(uniqueKeysWithValues:(ShopNativeAccess.inputs[key] ?? []).map { ($0,J.string("$state." + $0)) })
                return J.object(["id":.string(key),"operation":.string(key),"input":.object(refs)])
            }
            var nodes = keys.map { J.object(["type":.string("result"),"action":.string($0),"itemsKey":.string("items"),
                                            "fields":.array([.string("id")])]) }
            if let extra { nodes.append(extra) }
            let fields = J.object(["resource":.string(""),"page":.string("1"),"product":.string(""),"item":.string(""),
                                  "location":.string(location),"threshold":.string("5"),"days":.string("60")])
            var body = J.object(["presentationVersion":.number(4),"title":.string("Shopify"),"actions":.array(actions),
                                 "layout":.array(nodes),"state":fields])
            if automatic {
                body = body.updating("dataSources",.array([.object(["id":.string("list"),"operation":.string("products")])]))
            }
            return try ComponentPage(body,tables:["en":.object(["view.shopify":.string("Shopify")])])
        }
    }

    @Test func liveAccessDropsOldResultsWithoutAutomaticReads() async throws {
        let host = Host()
        await host.client.refresh(force:true)
        let page = try host.page()
        let lease = try #require(ComponentServiceDraft(host.client,binding:host.binding,page:page))
        let access = try #require(ShopNativeAccess(host.client,binding:host.binding,page:page))
        #expect(access.allowed == Set(host.keys) && access.shop == host.shop)
        #expect(lease.current(host.client,binding:host.binding,page:page,online:true))
        #expect(!lease.current(host.client,binding:host.binding,page:page,online:false))
        #expect(!lease.current(host.client,binding:host.binding,page:page,online:true,now:.now.addingTimeInterval(86401)))
        let preset = try host.page(location:"42")
        let automatic = try host.page(automatic:true)
        #expect(!ShopNativeAccess.accepts(preset) && !ShopNativeAccess.accepts(automatic))
        let input = J.object(["type":.string("input"),"id":.string("location"),"title":.string("Choose ID")])
        let injected = try host.page(extra:.object(["type":.string("stack"),"children":.array([input])]))
        #expect(!ShopNativeAccess.accepts(injected))
        host.orders = false
        await host.client.refresh(force:true)
        let stock = try #require(ShopNativeAccess(host.client,binding:host.binding,page:page))
        #expect(stock.allowed == access.allowed.subtracting(["orders"]))
        #expect(!lease.current(host.client,binding:host.binding,page:page,online:true))
        let refreshed = try #require(ComponentServiceDraft(host.client,binding:host.binding,page:page))
        host.account = UUID().uuidString
        await host.client.refresh(force:true)
        #expect(!refreshed.current(host.client,binding:host.binding,page:page,online:true))
        let switched = try #require(ShopNativeAccess(host.client,binding:host.binding,page:page))
        #expect(switched.accountID != stock.accountID)
        host.active = false
        await host.client.refresh(force:true)
        #expect(ShopNativeAccess(host.client,binding:host.binding,page:page) == nil)
        #expect(host.calls.isEmpty)
    }
}

extension GroupShopNativeTests {
    @Test func orderLinksAreBoundBeforeRedactingTheNativeSelection() async throws {
        let host = Host()
        await host.client.refresh(force:true)
        let page = try host.page()
        let action = try #require(page.action("orders"))
        let operation = try #require(host.client.nativeHostOperation(action,page:host.binding))
        try #require(ServiceLinks.privateOutput(operation))

        // ShopOrderPage uses the order GID suffix, never the display number.
        let base = "https://" + shop + "/admin/orders/"
        let first = "9007199254740992", second = "9007199254740993"
        let order = J.object(["id":.string(first),"number":.number(42),"currency":.string("USD"),
                              "amount":.string("12.30"),"payment":.string("PAID"),"fulfillment":.string("FULFILLED"),
                              "createdAt":.string("2026-12-01T08:00:00Z"),"updatedAt":.string("2026-12-02T12:00:00Z"),
                              "url":.string(base + first)])
        let sibling = order.updating("id",.string(second)).updating("url",.string(base + second)).updating("payment",nil)
        var form = try submit(.first("orders",shop:shop),[order,sibling],[
            "status":.string("partial"),"from":.string("2026-10-27T12:00:00Z"),"to":.string("2026-12-26T12:00:00Z")
        ])
        let raw = try #require(form.result)
        #expect(ShopNativeSelection(form,shop:shop) == nil)

        // ComponentDashboard consumes URLs for host buttons before updating the form.
        let links = try #require(ServiceLinks(operation:operation,result:raw,resources:[shop]))
        let group = try #require(links.group)
        #expect(group.matches(subject:shop + ":123",endpoint:"https://" + shop))
        #expect(!group.matches(subject:other + ":123",endpoint:"https://" + shop))
        #expect(!group.matches(subject:shop + ":123",endpoint:"https://" + other))
        form.result = ComponentServiceLinks.pageOutput(raw)
        let visible = try #require(ShopNativeSelection(form,shop:shop))
        #expect(visible.rows == [order.updating("url",nil),sibling.updating("url",nil)])
        for (index,row) in visible.rows.enumerated() {
            let target = try #require(group.destination(column:"url",item:row,index:index))
            #expect(target.url.absoluteString == base + row.fieldID)
            #expect(group.destination(column:"url",item:row,index:1-index) == nil)
            #expect(group.destination(column:"amount",item:row,index:index) == nil)
        }
        #expect(ShopNativeSelection(form,shop:other) == nil)
        #expect(ServiceLinks(operation:operation,result:raw,resources:[other]) == nil)
        for wrong in ["https://" + other + "/admin/orders/" + first,base + second,base + "42",base + first + "?view=all"] {
            let bad = raw.updating("items",.array([order.updating("url",.string(wrong)),sibling]))
            #expect(ServiceLinks(operation:operation,result:bad,resources:[shop]) == nil)
        }
        form.result = ComponentServiceLinks.pageOutput(raw.updating("items",.array([order.updating("customer",.string("hidden"))])))
        #expect(ShopNativeSelection(form,shop:shop) == nil)
        #expect(host.calls.isEmpty)
    }
}
