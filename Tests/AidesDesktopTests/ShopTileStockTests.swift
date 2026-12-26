import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ShopTileStockTests {
    private let fields = ComponentJSON.object(["resource":.string("demo.myshopify.com"),
        "location":.string("100"),"threshold":.number(5)])

    private func variant(_ id: String, available: Double) -> ComponentJSON {
        .object(["title":.string("Blue"),"id":.string(id),"sku":.string("same"),
                 "available":.number(available),"onHand":.number(9),"state":.string("known"),
                 "tracked":.bool(true),"location":.string("100")])
    }

    private func response(_ rows: [ComponentJSON]) -> ComponentJSON {
        .object(["source":.string("Shopify"),"resource":fields["resource"]!,"location":fields["location"]!,
                 "threshold":.number(5),"warehouse":.string("West"),"page":.number(1),"next":.number(2),
                 "status":.string("partial"),"checked":.number(5),"unknown":.number(1),"untracked":.number(1),
                 "items":.array(rows),"asOf":.string("2026-11-01T23:45:00Z")])
    }

    @Test func localThresholdDefaultAndBounds() throws {
        let schema = ComponentJSON.object(["properties":.object(["threshold":.object(["type":.string("integer"),
            "default":.number(5)])])])
        #expect(ComponentConfiguration.applyingDefaults(schema,to:fields.updating("threshold",nil)) == fields)
        for number in [-999999.0, -1, 0, 999999] {
            let edited = fields.updating("threshold",.number(number))
            #expect(ComponentConfiguration.applyingDefaults(schema,to:edited) == edited)
            #expect(ShopTileFilter(edited)?.threshold == Int(number))
        }
        for value in [ComponentJSON.number(-1000000),.number(1000000),.number(1.5),.string("5"),.null] {
            #expect(ShopTileFilter(fields.updating("threshold",value)) == nil)
        }
        #expect(ShopTileFilter(fields.updating("resource",.string("demo.myshopify.com.evil"))) == nil)
        #expect(ShopTileFilter(fields.updating("location",.string("01"))) == nil)
        #expect(ShopTileFilter(fields.updating("page",.number(2))) == nil)
    }

    @Test func unknownDoesNotEraseMeasuredAvailableOrBecomeZero() throws {
        let filter = try #require(ShopTileFilter(fields))
        let incomplete = variant("3",available:4).updating("state",.string("unknown")).updating("onHand",nil)
        let data = response([variant("1",available:-2),variant("2",available:0),incomplete])
        let stock = try #require(ShopTileStock(data,filter:filter))
        #expect(stock.variants.map(\.available) == [-2,0,4])
        #expect(stock.variants.map(\.id) == ["1","2","3"])
        #expect(stock.checked == 5 && stock.unknown == 1 && stock.untracked == 1 && stock.hasMore)
        #expect(ShopTileStock(response([]),filter:filter)?.hasMore == true)
        let empty = response([]).updating("next",nil).updating("unknown",.number(0)).updating("status",.string("empty"))
        #expect(ShopTileStock(empty,filter:filter)?.variants.isEmpty == true)
    }

    @Test func rejectMismatchedScopeStatusAndMalformedRows() throws {
        let filter = try #require(ShopTileFilter(fields))
        let row = variant("1",available:4), data = response([row])
        for bad in [data.updating("resource",.string("other.myshopify.com")),data.updating("page",.number(2)),
                    data.updating("location",.string("101")),data.updating("threshold",.number(4)),
                    data.updating("status",.string("offline")),data.updating("status",.string("rateLimited")),
                    data.updating("unknown",.number(6)),data.updating("warehouse",nil),response([row,row])] {
            #expect(ShopTileStock(bad,filter:filter) == nil)
        }
        for bad in [row.updating("available",nil),variant("1",available:5),row.updating("tracked",.bool(false)),
                    row.updating("location",.string("101")),row.updating("id",.string("same"))] {
            #expect(ShopTileStock(response([bad]),filter:filter) == nil)
        }
    }
}
