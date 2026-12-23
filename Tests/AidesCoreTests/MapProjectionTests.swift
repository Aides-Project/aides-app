import AidesCore
import Foundation
import Testing

struct MapProjectionTests {
    typealias J = ComponentJSON
    let point = MapPoint(latitude: 48.85, longitude: 2.35)!.json

    @Test func limits() throws {
        #expect(MapPoint(latitude: -90, longitude: 180) != nil)
        #expect(MapPoint(latitude: .nan, longitude: 0) == nil)
        #expect(MapPoint(latitude: 0, longitude: .infinity) == nil)
        #expect(MapPoint(latitude: 0, longitude: -181) == nil)
        #expect(MapPoint(.object(["latitude": .string("9"),"longitude": .number(10)])) == nil)
        let row: J = .object(["name": .string("Place"),"address": .string(""),"point": point])
        #expect(MapProjection(operation: "search", data: .object(["items": .array([row,row])])) != nil)
        #expect(MapProjection(operation: "search", data: .object(["items": .array(Array(repeating: row,count: 11))])) == nil)
        #expect(MapProjection(operation: "geocode", data: .object(["items": .array([row]),"url": .string("")])) == nil)
        #expect(MapProjection(operation: "locate", data: .object(["point": point])) == .location(MapPoint(point)!))
        #expect(MapProjection(operation: "open", data: .object(["opened": .bool(false)])) == nil)
        func route(_ pts: [J], _ duration: Double) -> MapProjection? {
            MapProjection(operation: "route", data: .object(["points": .array(pts),
                "seconds": .number(duration), "meters": .number(55)]))
        }
        #expect(route([point,point], 20) != nil)
        #expect(route([point,.null,point], 20) == nil)
        #expect(route([point,point], .nan) == nil)
        #expect(route(Array(repeating: point,count: 257), 1) == nil)
    }

    @Test func input() {
        #expect(MapProjection.accepts(operation: "search", input: .object(["query": .string("图书馆")])))
        for q in [" ", "x\naddress", String(repeating:"城",count:86)] {
            #expect(!MapProjection.accepts(operation: "geocode", input: .object(["query": .string(q)])))
        }
        #expect(MapProjection.accepts(operation: "locate", input: .object([:])))
        #expect(!MapProjection.accepts(operation: "locate", input: .object(["device": .string("other")])))
        #expect(MapProjection.accepts(operation: "open", input: .object(["to": point])))
        #expect(!MapProjection.accepts(operation: "open", input: .object(["to": point,"url": .string("file:")])))
        let to = MapPoint(latitude: 12, longitude: 45)!.json
        #expect(MapProjection.accepts(operation: "route", input: .object(["from": point,"to": to,"mode": .string("walking")])))
        #expect(!MapProjection.accepts(operation: "route", input: .object(["from": point,"to": to,"mode": .string("any")])))
    }

    @Test func mapControl() throws {
        let node: J = .object(["type": .string("map"),"title": .string("map.title")])
        let action: J = .object(["id": .string("open"),"operation": .string("open"),
                                "input": .object(["to": .string("$state.to")])])
        let fields: [String:J] = ["layout": .array([node]),"presentationVersion": .number(4),
            "actions": .array([action]),"state": .object(["to": .string("")])]
        try NativePresentation.validate(.object(fields))
        for (field,value): (String,J) in [
            ("presentationVersion", .number(3)),("actions",.array([action,action])),
            ("state",.object(["to":point])),("layout",.array([node,node])),
            ("layout",.array([.object(["type":.string("stack"),"children":.array([node])])])),
            ("dataSources",.array([action])),("configuration",.object([:])),
            ("layout",.array([.object(["type":.string("map"),"title":.string("m"),"source":.string("x")])]))
        ] {
            var invalid = fields
            invalid[field] = value
            #expect(throws: (any Error).self) { try NativePresentation.validate(.object(invalid)) }
        }
        #expect(!HostCapability.accepts(.object(["apple":.number(1)]),advertised:HostCapability.capabilities(for:"0.8.0")))
    }
}
