import AidesCore
import Foundation
import Testing
import os
@testable import AidesServer

private actor MiroServer {
    typealias F = MiroFixture
    enum Failure { case third, moved, revoked, lost, altered, locked, none }
    let failure: Failure
    private(set) var writes = [String]()
    private(set) var items: [String:CJ]
    let scope: MiroScope
    private let ledger = OSAllocatedUnfairLock(initialState: MiroSequence())

    init(_ failure: Failure = .none) throws {
        scope = try F.scope()
        self.failure = failure
        let firstFrame = F.frame, secondFrame = F.item("12","frame",x: 900,y: 300,size: 1000)
        var rows: [String:CJ] = ["11":firstFrame,"12":secondFrame,"99":F.item("99","shape")]
        for i in 1...6 {
            rows[String(i)] = F.item(String(i), i == 2 ? "shape" : "sticky_note", x: 100 + i * 10,
                frame: i <= 3 ? "11" : "12", fields: ["isLocked":.bool(failure == .locked && i == 6)])
        }
        items = rows
    }

    nonisolated func api(_ scope: MiroScope) -> MiroAPI {
        MiroAPI(scope: scope, send: { request in
            if case .move(let patch) = request { try self.ledger.withLock { try $0.begin(patch, approved: scope.input) } }
            let response = try await self.handle(request)
            if case .move(let patch) = request { try self.ledger.withLock { try $0.acknowledge(patch, id: response["id"]) } }
            return response
        }, confirm: { patch, row in try self.ledger.withLock { try $0.confirm(patch, readback: row) } })
    }

    func preview() async throws -> (CJ,[CJ]) {
        let result = try await api(scope).runRead()
        let rows = try #require(result["items"]?.list)
        let moves: [CJ] = try (1...6).map { i in
            let row = try #require(rows.first { $0["id"] == .string(String(i)) })
            let destination = (i <= 3 ? -900 : 400) + 200
            return .object(["id":row["id"] ?? .null,"version":row["version"] ?? .null,"frame":row["frame"] ?? .null,
                            "fromX":row["x"] ?? .null,"fromY":row["y"] ?? .null,
                            "x":.int(destination),"y":.int((i-1)%3 * 200)])
        }
        return try (#require(result["boardVersion"]),moves)
    }

    func layout() async throws -> MiroAPI {
        let (version,moves) = try await preview()
        return try api(F.scope("move", ["boardVersion":version,"moves":.array(moves)]))
    }

    private func handle(_ request: MiroWire) throws -> CJ {
        switch request {
        case let .get(path,_):
            if path == scope.path { return F.board }
            if path == scope.path + ["items"] { return F.page(Array(items.values)) }
            if path == scope.path + ["connectors"] { return F.page([]) }
            let id = try #require(path.last)
            if failure == .moved && id == "3" { return F.item("3", x: 333, frame: "11") }
            guard path == scope.path + ["items",id], let value = items[id] else { throw ComponentAdapterError.denied }
            return value
        case .move(let patch):
            let id = patch.move.id
            writes.append(id)
            if failure == .revoked && id == "3" { throw ComponentAdapterError.denied }
            if failure == .third && id == "3" { throw MiroRejected(code: 400) }
            var fields = try #require(items[id]?.objectValue)
            #expect(patch.body.objectValue?.count == 1)
            #expect(patch.body["position"]?["x"] == .int(200))
            fields["position"] = patch.body["position"]
            if failure == .altered { fields["data"] = .object(["content":.string("changed by someone else")]) }
            items[id] = .object(fields)
            if failure == .lost && id == "3" { throw ComponentAdapterError.unknown }
            return .object(fields)
        case let .create(path,body):
            let kind = path.last == "shapes" ? "shape" : "sticky_note"
            #expect(path == scope.path + [kind == "shape" ? "shapes" : "sticky_notes"])
            #expect(body["data"]?["content"] == .string("&lt;new&gt; &amp; local"))
            #expect(body["position"]?["x"] == .int(300))
            let item = F.item("55",kind,x: 300,y: 400,frame: "11",size: 200,fields: ["data":body["data"] ?? .null])
            writes.append("55")
            items["55"] = item
            return item
        case let .edit(path,body):
            let id = try #require(path.last)
            #expect(path == scope.path + [id == "1" ? "sticky_notes" : "shapes",id])
            #expect(body.objectValue?.count == 1 && body["data"]?.objectValue?.count == 1)
            var fields = try #require(items[id]?.objectValue)
            fields["data"] = .object(["content":body["data"]?["content"] ?? .null,"shape":.string("square")])
            items[id] = .object(fields)
            writes.append(id)
            return .object(fields)
        }
    }
}

struct GroupS05WriteTests {
    typealias F = MiroFixture

    @Test func positionsOnlyAcrossFrames() async throws {
        let server = try MiroServer()
        let before = await server.items
        let api = try await server.layout()
        let result = try await api.runWrite()
        #expect(result["completed"] == .int(6) && result["status"] == .string("ok"))
        let after = await server.items
        #expect(before["99"] == after["99"])
        for id in before.keys {
            #expect(after[id]?["data"] == before[id]?["data"])
            #expect(after[id]?["parent"] == before[id]?["parent"])
        }
        await #expect(throws: ComponentAdapterError.conflict) { try await api.runWrite() }
        #expect(await server.writes == ["1","2","3","4","5","6"])
    }

    @Test func partialAndAmbiguousOutcomes() async throws {
        for kind in [MiroServer.Failure.third,.lost,.moved] {
            let server = try MiroServer(kind)
            let api = try await server.layout()
            let result = try await api.runWrite()
            #expect(result["status"] == .string("partial") && result["completed"] == .int(2))
            let state = kind == .lost ? "unknown" : kind == .third ? "failed" : "conflict"
            #expect(result["items"]?.list.map { $0["state"]?.text } == ["moved","moved",state,"skipped","skipped","skipped"])
            await #expect(throws: ComponentAdapterError.conflict) { try await api.runWrite() }
            let expected = kind == .moved ? ["1","2"] : ["1","2","3"]
            #expect(await server.writes == expected)
        }
        let altered = try MiroServer(.altered)
        let result = try await altered.layout().runWrite()
        #expect(result["items"]?.list.first?["state"] == .string("unknown"))
        #expect(await altered.writes == ["1"])
    }

    @Test func revokeOrLocked() async throws {
        let locked = try MiroServer(.locked)
        await #expect(throws: ComponentAdapterError.conflict) { try await locked.layout().runWrite() }
        #expect(await locked.writes.isEmpty)
        let revoked = try MiroServer(.revoked)
        await #expect(throws: ComponentAdapterError.denied) { try await revoked.layout().runWrite() }
        #expect(await revoked.writes == ["1","2","3"])
    }

    @Test func creationAndExplicitTextReplacement() async throws {
        for id in ["1","2"] {
            let server = try MiroServer()
            let (version,rows) = try await server.preview()
            let edit = try F.scope("edit", ["boardVersion":version,"id":.string(id),
                "version":rows[id == "1" ? 0 : 1]["version"] ?? .null, "text":.string("New caption")])
            let edited = try await server.api(edit).runWrite()
            #expect(edited["items"]?.list.first?["title"] == .string("New caption"))
            let (next,_) = try await server.preview()
            let create = try F.scope("create", ["boardVersion":next,"kind":.string(id == "1" ? "sticky_note" : "shape"),
                "shape":.string(id == "1" ? "square" : "circle"),"frame":.string("11"),"text":.string("<new> & local"),
                "x":.int(-600),"y":.int(200)])
            let created = try await server.api(create).runWrite()
            #expect(created["items"]?.list.first?["id"] == .string("55"))
            #expect(created["items"]?.list.first?["title"] == .string("<new> & local"))
        }
    }
}
