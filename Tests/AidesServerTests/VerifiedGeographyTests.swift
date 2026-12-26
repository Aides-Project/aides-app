import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct VerifiedGeographyTests {
    private let route: CJ = .object(["kind": .string("route"), "title": .string("Untrusted")])
    private let map: CJ = .object(["kind": .string("map")])

    @Test func onlyDeclaredFieldsReachTheChartAndSeriesKeepOriginalOrder() throws {
        let csv = """
        ignored,经度,名称,路线,纬度
        private,179.9,A,一,12.2
        private,180,B,二,-90
        private,-179.9,C,一,12.4
        private,-180,D,二,90
        """
        let value = try #require(VerifiedReplyTable(csv: csv)?.chart(route))
        let chart = try ChatChart(value)
        #expect(!chart.sample && chart.kind == .route)
        #expect(chart.title == "名称 · 纬度 / 经度")
        #expect(chart.points.map(\.label) == ["A", "B", "C", "D"])
        #expect(chart.points.map(\.series) == ["一", "二", "一", "二"])
        #expect(chart.points.map(\.latitude) == [12.2, -90, 12.4, 90])
        #expect(chart.points.map(\.longitude) == [179.9, 180, -179.9, -180])
        let bytes = try JSONEncoder().encode(chart)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("private"))
        #expect(try ChatChart.decode(bytes) == chart)
    }

    @Test func proposalsCannotSupplyValuesSwapAxesOrCreateLinksBetweenSeries() throws {
        let csv = "Name,Lat,Lng,Series\nA,42,50,First\nB,43,49,Second"
        let table = try #require(VerifiedReplyTable(csv: csv))
        #expect(table.chart(route) == nil)
        #expect(table.chart(map) != nil)
        let valid: [String: CJ] = ["kind": .string("map"), "xLabel": .string("Lng"), "yLabel": .string("Lat")]
        #expect(table.chart(.object(valid)) != nil)
        for key in ["xLabel", "yLabel", "sample", "points", "latitude", "longitude", "unit", "timeZone"] {
            var fields = valid
            fields[key] = .string(key == "xLabel" ? "Lat" : "Lng")
            #expect(table.chart(.object(fields)) == nil)
        }
    }

    @Test func invalidOrAmbiguousCoordinatesNeverProduceAPartialRoute() {
        for bad in ["91,0", "-90.01,5", "0,180.01", "0,-181", "NaN,1", "0,Inf", "1e309,0", "1e-999,0", ",0", "1,", "3°,5"] {
            let table = VerifiedReplyTable(csv: "label,latitude,longitude\nA,10,20\nB," + bad + "\nC,20,30")
            #expect(table?.chart(map) == nil)
            #expect(table?.chart(route) == nil)
        }
        for bad in ["label,x,y\nA,1,2", "label,lat,latitude,lon\nA,1,2,3", "name,place,lat,lon\nA,B,1,2",
                    "name,lat,lon,lng\nA,1,2,3", "label,lat,lon\n ,1,2", "address,lat,lon\nA,1,2"] {
            #expect(VerifiedReplyTable(csv: bad)?.chart(map) == nil)
        }
        let single = VerifiedReplyTable(csv: "label,latitude,longitude\nA,0,0")
        #expect(single?.chart(map) != nil)
        #expect(single?.chart(route) == nil)
    }
}
