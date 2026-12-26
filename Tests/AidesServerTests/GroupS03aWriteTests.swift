import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Synthetic service state is independent of the adapter. Record a mutation
/// before losing a response so a blind replay would be observable.
private actor AsanaServer {
    typealias F = AsanaFixture
    var current: CJ
    var writes = 0
    let mode: String
    var story: CJ?

    init(_ mode: String = "", current: CJ = F.task()) {
        self.mode = mode
        self.current = current
    }

    func send(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> CJ {
        func reply(_ data: CJ) -> CJ { .object(["data":data]) }
        switch command {
        case .get:
            switch path {
            case ["users","me"]: return reply(mode == "subject" ? F.ref("999") : F.identity)
            case ["projects","22"]:
                if query.first?.value?.contains("members") == true {
                    return reply(.object(["gid":.string("22"),"archived":.bool(false),"workspace":F.ref("11"),
                        "members":.array([.object(["gid":.string("77"),"name":.string("Taylor")])])]))
                }
                return reply(F.info)
            case ["tasks","55"],["tasks","56"]:
                if mode == "revoked" && writes > 0 { throw ComponentAdapterError.denied }
                return reply(current)
            case ["sections","33"]: return reply(mode == "foreign" ? F.ref("33") : F.section)
            case ["stories","91"]: return reply(story ?? .null)
            default: throw ComponentAdapterError.invalid
            }
        case .replace(let envelope):
            guard path == ["tasks","55"], let changes = envelope["data"]?.objectValue, changes.count == 1,
                  let (key,value) = changes.first, var data = current.objectValue else {
                throw ComponentAdapterError.invalid
            }
            switch key {
            case "assignee": data[key] = value == .null ? .null : F.ref(value.text)
            case "due_at","due_on":
                data["due_on"] = .null
                data["due_at"] = .null
                data[key] = value
            case "completed": data[key] = value
            default: throw ComponentAdapterError.invalid
            }
            writes += 1
            if mode != "ignore" { current = .object(data) }
            if mode == "lost" { throw ServiceTransportError.timeout }
            return reply(F.ref("55"))
        case .post(let envelope):
            guard let data = envelope["data"] else { throw ComponentAdapterError.invalid }
            let response: CJ
            switch path {
            case ["tasks"]:
                guard data == .object(["name":.string("Proofread"),"projects":.array([.string("22")])])
                else { throw ComponentAdapterError.denied }
                current = F.task("56",["memberships":.array([F.membership("22","33")]),"name":.string("Proofread")])
                response = F.ref("56")
            case ["tasks","55","stories"]:
                guard data == .object(["text":.string("Ready")]) else { throw ComponentAdapterError.invalid }
                story = .object(["resource_subtype":.string("comment_added"),"gid":.string("91"),
                    "target":F.ref("55"),"text":.string("Ready"),"created_by":F.ref(mode == "forged" ? "9" : "42")])
                response = F.ref("91")
            case ["sections","33","addTask"]:
                guard data == .object(["task":.string("55")]) else { throw ComponentAdapterError.denied }
                current = F.task("55",["memberships":.array([F.membership("22","33"),
                    F.membership("23",mode == "collateral" ? "91" : "34")])])
                response = .object([:])
            default: throw ComponentAdapterError.invalid
            }
            writes += 1
            return reply(response)
        default: throw ComponentAdapterError.denied
        }
    }
}

struct GroupS03aWriteTests {
    typealias F = AsanaFixture

    private func client(_ server: AsanaServer, _ op: String, _ extras: [String:String] = [:],
                        observed: CJ = F.task()) throws -> AsanaAPI {
        let read = try F.scope("tasks")
        var fields = op == "create" ? ["projectVersion":try read.version(F.info),"title":"Proofread"] :
            ["id":"55","version":try read.version(observed),"previous":"Release"]
        fields.merge(extras) { _,new in new }
        return try AsanaAPI(scope:F.scope(op,fields),now:F.now) { try await server.send($0,$1,$2) }
    }

    @Test func mutationsVerifiedByReadBack() async throws {
        let changes: [(String,[String:String])] = [
            ("create",[:]),("comment",["message":"Ready"]),("move",["section":"33","sectionName":"Ready"]),
            ("assign",["member":"77","memberName":"Taylor"]),("assign",["member":"none","memberName":"none"]),
            ("due",["due":"2026-12-31"]),("due",["due":"2026-12-31T06:00:00+08:00"]),
            ("due",["due":"clear"]),("complete",[:])
        ]
        for (op,extras) in changes {
            let server = AsanaServer()
            let result = try await client(server,op,extras).write()
            #expect(result["verified"] == .bool(true))
            #expect(await server.writes == 1)
            let item = try #require(result["items"]?.list.first)
            #expect(item["id"] == .string(op == "create" ? "56" : "55"))
            if op == "comment" { #expect(item["comment"] == .string("91")) }
            if op == "move" { #expect(item["section"] == .string("33") && item["shared"] == .bool(true)) }
            if op == "complete" {
                let saved = await server.current
                let reopened = try await client(server,"reopen",observed:saved).write()
                #expect(reopened["items"]?.list.first?["state"] == .string("open"))
                #expect(await server.writes == 2)
            }
        }
    }

    @Test func failBeforeDispatch() async throws {
        for (mode,op,extras) in [
            ("subject","complete",["previous":"Release"]),("","complete",["previous":"Renamed"]),
            ("foreign","move",["section":"33","sectionName":"Ready"]),
            ("","assign",["member":"77","memberName":"Different"]),
            ("","due",["due":"2025-02-29"]),("","create",["projectVersion":String(repeating:"0",count:64)])
        ] {
            let server = AsanaServer(mode)
            let api = try client(server,op,extras)
            await #expect(throws: ComponentAdapterError.self) { try await api.write() }
            #expect(await server.writes == 0)
        }
    }

    @Test func unchangedOtherProjectsAndNoReplay() async throws {
        for (mode,op,extras) in [
            ("collateral","move",["section":"33","sectionName":"Ready"]),
            ("forged","comment",["message":"Ready"]),("ignore","complete",[:]),
            ("revoked","complete",[:]),("lost","complete",[:])
        ] {
            let server = AsanaServer(mode)
            let api = try client(server,op,extras)
            await #expect(throws:(any Error).self) { try await api.write() }
            #expect(await server.writes == 1)
            if mode == "lost" {
                #expect(await server.current["completed"] == .bool(true))
                await #expect(throws: ComponentAdapterError.conflict) { try await api.write() }
                #expect(await server.writes == 1)
            }
        }
    }

    @Test func wireAndBackoff() async throws {
        func decode(_ status: Int, _ payload: String = "") throws -> CJ {
            try GroupS03a.decode(.init(status:status,headers:["content-type":"application/json","retry-after":"12"],
                                         body:Data(payload.utf8)))
        }
        #expect(try decode(200,#"{"data":[]}"#)["data"] == .array([]))
        for code in [429,503] { #expect(throws:AsanaRetry(seconds:12)) { try decode(code) } }
        for code in [401,403] { #expect(throws:ComponentAdapterError.denied) { try decode(code) } }
        for invalid in [#"{"data":[],"errors":[]}"#,#"{"data":{},"data":{}}"#,#"{"data":null}"#] {
            #expect(throws:ComponentAdapterError.invalid) { try decode(200,invalid) }
        }
        let gate = AsanaGate(), now = ContinuousClock.now, id = UUID()
        await gate.delay(id,seconds:12,now:now)
        await #expect(throws:AsanaRetry(seconds:12)) { try await gate.check(id,now:now) }
        try await gate.check(UUID(),now:now)
        try await gate.check(id,now:now + .seconds(12))
    }
}
