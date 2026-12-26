import AidesCore
import Foundation
import os
import Testing
@testable import AidesServer

extension MiroFixture {
    static let board = CJ.object(["id":.string("uXjVOabc123="),"team":.object(["id":.string("120")]),
                                  "name":.string("Private title"),"policy":.object(["sharing":.string("team")])])
    static func item(_ id: String, _ type: String = "sticky_note", x: Int = 120, y: Int = 140,
                     frame: String? = nil, size: Int = 100, fields: [String:CJ] = [:]) -> CJ {
        var row: [String:CJ] = ["id":.string(id),"type":.string(type),
            "position":.object(["x":.int(x),"y":.int(y),"origin":.string("center"),
                "relativeTo":.string(frame == nil ? "canvas_center" : "parent_top_left")]),
            "geometry":.object(["width":.int(size),"height":.int(size)]),
            "data":.object(["content":.string("<p>Private &amp; local</p>"),"shape":.string("square")]),
            "createdBy":.object(["name":.string("Never project")])]
        if let frame { row["parent"] = .object(["id":.string(frame)]) }
        return .object(row.merging(fields) { _,new in new })
    }
    static let frame = item("11","frame",x: -400,y: 300,size: 1000)
    static let note = item("1",frame: "11")
    static let shape = item("2","shape", x: -240)
    static let line = CJ.object(["id":.string("3"),"startItem":.object(["id":.string("1")]),
                                 "endItem":.object(["id":.string("2")]),"shape":.string("curved")])
    static func page(_ items: [CJ], cursor: String? = nil) -> CJ {
        .object(["data":.array(items),"cursor":cursor.map(CJ.string) ?? .null,
                 "links":.object(["next":.string("https://example.invalid")])])
    }
    static func read(_ scope: MiroScope, metadata: CJ = board, cycle: Bool = false) -> MiroAPI {
        MiroAPI(scope: scope, send: { command in
            guard case let .get(path, query) = command else { throw ComponentAdapterError.denied }
            if path == scope.path { return metadata }
            if path == scope.path + ["connectors"], scope.operation == "board" { return page([line]) }
            guard path == scope.path + ["items"], query.first?.value == "50" else { throw ComponentAdapterError.denied }
            if cycle { return page([], cursor: "loop") }
            if query.count == 1 { return page([note,shape], cursor: "abc+123==") }
            guard query.last == URLQueryItem(name: "cursor", value: "abc+123==") else { throw ComponentAdapterError.denied }
            return page([frame])
        }, confirm: { _,_ in throw ComponentAdapterError.denied })
    }
}

struct GroupS05ReadTests {
    typealias F = MiroFixture
    @Test func frameProjectionAndConnectors() async throws {
        let result = try await F.read(F.scope()).runRead()
        let rows = try #require(result["items"]?.list)
        #expect(rows.count == 4 && result["status"] == .string("ok"))
        #expect(rows[0]["x"] == .int(-780) && rows[0]["y"] == .int(-60))
        #expect(rows[0]["localX"] == .int(120) && rows[0]["localY"] == .int(140))
        #expect(rows[0]["title"] == .string("Private & local") && rows[0]["createdBy"] == nil)
        #expect(rows[1]["x"] == .int(-240) && rows[1]["kind"] == .string("shape"))
        #expect(rows[2]["editable"] == .bool(false))
        #expect(rows[3]["start"] == .string("1") && rows[3]["end"] == .string("2"))
        #expect(result["boardVersion"]?.stringValue?.count == 64)
    }
    @Test func widgetMinimizationAndBoundaries() async throws {
        let scope = try F.scope("count", ["frame":.string("11")], caller: "widget")
        let result = try await F.read(scope).runRead()
        #expect(result["count"] == .int(1) && result["items"] == .array([]))
        #expect(result["boardVersion"] == nil && result["name"] == nil && result["link"] == nil)
        let foreign = CJ.object(["id":.string(scope.board),"team":.object(["id":.string("12")]),"name":.string("Foreign")])
        await #expect(throws: ComponentAdapterError.denied) { try await F.read(scope, metadata: foreign).runRead() }
        await #expect(throws: ServiceTransportError.pagination) { try await F.read(scope, cycle: true).runRead() }
    }
}

extension GroupS05ReadTests {
    @Test func emptyOfflineBackoffAndIncompletePages() async throws {
        let scope = try F.scope()
        for mode in ["empty","timeout","connection","throttle","partial"] {
            let api = MiroAPI(scope: scope, send: { request in
                guard case let .get(path, query) = request else { throw ComponentAdapterError.denied }
                if path == scope.path { return F.board }
                switch mode {
                case "timeout": throw ServiceTransportError.timeout
                case "connection": throw ServiceTransportError.connection
                case "throttle": throw MiroThrottle(seconds: 23)
                case "partial" where path.last == "items":
                    let id = Int(query.last?.name == "cursor" ? query.last?.value ?? "" : "1") ?? 0
                    return F.page([F.item(String(id))], cursor: String(id + 1))
                default: return F.page([])
                }
            }, confirm: { _,_ in throw ComponentAdapterError.denied })
            let result = try await api.runRead()
            switch mode {
            case "empty": #expect(result["status"] == .string("empty") && result["boardVersion"] != nil)
            case "partial":
                #expect(result["status"] == .string("partial") && result["boardVersion"] == nil)
                #expect(result["items"]?.list.count == 10)
            case "throttle": #expect(result["status"] == .string("rateLimited") && result["retryAfter"] == .int(23))
            default: #expect(result["status"] == .string("offline") && result["name"] == nil)
            }
        }
    }

    @Test func teamTransferWhileReading() async throws {
        let scope = try F.scope()
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let api = MiroAPI(scope: scope, send: { request in
            guard case let .get(path, _) = request else { throw ComponentAdapterError.denied }
            if path == scope.path {
                let count = checks.withLock { $0 += 1; return $0 }
                return count == 1 ? F.board : .object(["id":.string(scope.board),"team":.object(["id":.string("121")])])
            }
            return F.page(path.last == "items" ? [F.shape] : [])
        }, confirm: { _,_ in throw ComponentAdapterError.denied })
        await #expect(throws: ComponentAdapterError.denied) { try await api.runRead() }
        #expect(checks.withLock { $0 } == 2)
    }
}
