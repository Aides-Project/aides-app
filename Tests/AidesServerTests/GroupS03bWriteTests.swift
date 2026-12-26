import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// The remote state changes independently of the client and survives a lost
/// response. The adapter must never turn reconciliation into a second write.
private actor TrelloRemote {
    typealias F = TrelloFixture
    enum Mode { case ok, disconnect, wrongGap, changedAuthor, revoked }
    let mode: Mode
    let extra: [String:CJ]
    var cards: [CJ]
    private(set) var mutations = [CJ]()
    init(_ mode: Mode = .ok, cards: [CJ] = F.initial, extra: [String:CJ] = [:]) {
        self.mode = mode
        self.cards = cards
        self.extra = extra
    }

    nonisolated func api(_ scope: TrelloScope) -> TrelloAPI {
        TrelloAPI(scope:scope,now:F.now) { command,path,query in
            // Replay through the same command encoder, H02 credential injector
            // and strict response decoder, with no connection to a live board.
            let endpoint = try ServiceEndpoint(official:TrelloScope.origin)
            let route = try #require(TrelloScope.routes.first { $0.operation == scope.operation })
            let plan = try command.prepare(on:endpoint,path:path,action:route.action,headers:[:],profile:route.profile)
            var url = try endpoint.url(segments:path,query:query), headers = plan.headers
            let account = try HostAccount.decode(.object([
                "id":.id(UUID()),"generation":.id(UUID()),"workspace":.id(UUID()),"owner":.id(UUID()),
                "installation":.id(UUID()),"entry":.string("trello"),"declaration":.string("trello"),
                "origin":.string(TrelloScope.origin),"name":.string("Fixture"),"subject":.string(F.id(3)),
                "method":.string("token"),"privateNetwork":.bool(false),"permissions":.array([.string("read"),.string("write")])
            ]))
            try ServiceCredentials.apply("fixture-key:fixture-token",account:account,endpoint:endpoint,
                                         url:&url,headers:&headers,method:plan.method)
            #expect(headers["Authorization"] == #"OAuth oauth_consumer_key="fixture-key", oauth_token="fixture-token""#)
            #expect(url.host == "api.trello.com" && !url.absoluteString.contains("fixture-"))
            let received: ServiceCommand
            if plan.method == "GET" {
                #expect(plan.body == nil && !plan.mutating)
                received = .get
            } else {
                #expect(plan.mutating && headers["content-type"] == "application/json")
                let body = try ComponentJSONDocument.decode(#require(plan.body),path:"fixture")
                received = plan.method == "POST" ? .post(body) : .replace(body)
            }
            let reply = try await self.handle(received,path,query)
            return try GroupS03b.decode(ServiceResponse(status:200,headers:["content-type":"application/json"],
                body:JSONEncoder().encode(reply)))
        }
    }

    private func handle(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> CJ {
        let item = ["1","cards",F.id(10)]
        switch command {
        case .get:
            switch path {
            case ["1","members","me"]:
                if mode == .revoked { throw ComponentAdapterError.denied }
                return F.ref(3)
            case ["1","boards",F.id(2)]:
                return F.board(cards.filter { $0["closed"] == .bool(false) },extra)
            case ["1","actions",F.id(55)]:
                var action = try #require(F.action().objectValue)
                if mode == .changedAuthor { action["idMemberCreator"] = .string(F.id(4)) }
                return .object(action)
            default:
                guard path.count == 3, path.prefix(2) == ["1","cards"] else { throw ComponentAdapterError.denied }
                return try #require(cards.first { $0["id"] == .string(path[2]) })
            }
        case .post(let body):
            #expect(query.isEmpty)
            mutations.append(body)
            if path == item + ["actions","comments"] {
                #expect(body == .object(["text":.string("Hello")]))
                return F.action()
            }
            #expect(path == ["1","cards"])
            #expect(body == .object(["name":.string("Draft"),"idList":.string(F.id(6))]))
            let created = F.card(77,6,300,["name":.string("Draft")])
            cards.append(created)
            if mode == .disconnect { throw ComponentAdapterError.unknown }
            return created
        case .replace(let body):
            #expect(path == item && query.isEmpty)
            var change = try #require(body.objectValue)
            mutations.append(body)
            if mode == .wrongGap { change["pos"] = .number(300) }
            let old = try #require(cards[0].objectValue)
            cards[0] = .object(old.merging(change) { _, value in value })
            if mode == .disconnect { throw ComponentAdapterError.unknown }
            return cards[0]
        default: throw ComponentAdapterError.denied
        }
    }
}

struct GroupS03bWriteTests {
    typealias F = TrelloFixture
    private func prepared(_ name: String, cards: [CJ] = F.initial) async throws -> TrelloScope {
        let read = try F.api("cards",board:F.board(cards))
        let result = try await read.read()
        let row = try #require(result["items"]?.arrayValue?.first)
        var fields = ["id":F.id(10),"previous":"Card 10","version":try #require(row["version"]?.stringValue)]
        switch name {
        case "move":
            let preview = try await F.api("placement",["id":F.id(10),"section":F.id(6),"after":F.id(11)]).read()
            let placement = try #require(preview["items"]?.arrayValue?.first)
            for key in ["section","sectionName","after","afterName","before","beforeName","positionVersion"] {
                fields[key] = try #require(placement[key]?.stringValue)
            }
        case "assign": fields["member"] = F.id(4); fields["memberName"] = "M4"
        case "due": fields["due"] = "clear"
        case "comment": fields["message"] = "Hello"
        case "create":
            let board = try await F.api("sections").read()
            fields = ["projectVersion":try #require(board["projectVersion"]?.stringValue),
                      "section":F.id(6),"sectionName":"List 6","title":"Draft"]
        default: break
        }
        return try F.scope(name,fields)
    }

    @Test func mutationsAreIndependent() async throws {
        let actions: [(String,CJ)] = [
            ("move",.object(["idList":.string(F.id(6)),"pos":.number(150)])),
            ("assign",.object(["idMembers":.array([.string(F.id(4))])])),
            ("complete",.object(["dueComplete":.bool(true)])),
            ("reopen",.object(["dueComplete":.bool(false)])),("due",.object(["due":.null])),
            ("archive",.object(["closed":.bool(true)])),("comment",.object(["text":.string("Hello")])),
            ("create",.object(["name":.string("Draft"),"idList":.string(F.id(6))]))
        ]
        for (name,body) in actions {
            let cards = name == "reopen" ? [F.card(10,5,100,["dueComplete":.bool(true)])] : F.initial
            let remote = TrelloRemote(cards:cards)
            let api = remote.api(try await prepared(name,cards:cards))
            let reply = try await GroupS03b.run(api,gate:TrelloGate())
            #expect(await remote.mutations == [body])
            #expect(reply["verified"] == .bool(true))
            let row = try #require(reply["items"]?.arrayValue?.first)
            #expect(row["id"] == .string(F.id(name == "create" ? 77 : 10)))
            #expect(row["link"]?.stringValue?.hasPrefix("https://trello.com/c/") == true)
            if name == "comment" { #expect(row["comment"] == .string(F.id(55))) }
            if name == "archive" { #expect(row["state"] == .string("archived")) }
            if name == "move" { #expect(row["section"] == .string(F.id(6))) }
        }
    }

    @Test func reviewedGapChangedOrListClosed() async throws {
        let scope = try await prepared("move")
        let closed: CJ = .object(["id":.string(F.id(6)),"idBoard":.string(F.id(2)),"closed":.bool(true)])
        let changes = [
            TrelloRemote(cards:[F.initial[0],F.card(11,5,200),F.initial[2]]),
            TrelloRemote(cards:[F.initial[0],F.initial[1],F.card(12,6,300)]),
            TrelloRemote(cards:F.initial + [F.card(14,6,125)]),
            TrelloRemote(cards:[F.card(10,5,100,["name":.string("Changed")]),F.initial[1],F.initial[2]]),
            TrelloRemote(extra:["lists":.array([closed])]),
            TrelloRemote(extra:["prefs":.object(["permissionLevel":.string("public")])])
        ]
        for remote in changes {
            await #expect(throws:ComponentAdapterError.conflict) { try await remote.api(scope).write() }
            #expect(await remote.mutations.isEmpty)
        }
        let revoked = TrelloRemote(.revoked)
        await #expect(throws:ComponentAdapterError.denied) { try await revoked.api(scope).write() }
        #expect(await revoked.mutations.isEmpty)
    }

    @Test func noReplayOnUncertaintyOrStaleApprovals() async throws {
        for (op,mode) in [("move",TrelloRemote.Mode.wrongGap),("comment",.changedAuthor),("create",.disconnect)] {
            let remote = TrelloRemote(mode)
            let api = remote.api(try await prepared(op))
            await #expect(throws:ComponentAdapterError.unknown) { try await GroupS03b.run(api,gate:TrelloGate()) }
            #expect(await remote.mutations.count == 1)
            if op == "create" {
                let check = try await remote.api(F.scope("cards")).read()
                #expect(check["items"]?.arrayValue?.filter { $0["id"] == .string(F.id(77)) }.count == 1)
            }
        }
        let remote = TrelloRemote()
        let accepted = remote.api(try await prepared("move"))
        _ = try await accepted.write()
        await #expect(throws:ComponentAdapterError.conflict) { try await accepted.write() }
        #expect(await remote.mutations.count == 1)
    }

    @Test func constrainedHTTPAndRecovery() async throws {
        func response(_ code: Int, _ body: String = "{}") -> ServiceResponse {
            ServiceResponse(status:code,headers:["retry-after":"12","content-type":"application/json"],body:Data(body.utf8))
        }
        for code in [429,503] {
            #expect(throws:TrelloDelay(seconds:12)) { try GroupS03b.decode(response(code)) }
        }
        #expect(throws:ComponentAdapterError.denied) { try GroupS03b.decode(response(401)) }
        #expect(throws:ComponentAdapterError.invalid) { try GroupS03b.decode(response(200,#"{"id":1,"id":2}"#)) }
        #expect(try GroupS03b.decode(response(200,"[]")) == .array([]))
        #expect(throws:ComponentAdapterError.invalid) { try GroupS03b.decode(response(200,#"[{"id":1,"id":2}]"#)) }
        #expect(throws:ComponentAdapterError.invalid) { try GroupS03b.decode(response(200,#"[],"x":0"#)) }
        let scope = try F.scope("cards")
        let gate = TrelloGate(), generation = UUID(), start = ContinuousClock.now
        await gate.delay(generation,seconds:12,now:start)
        let waiting = TrelloAPI(scope:scope,now:F.now) { _,_,_ in
            try await gate.check(generation,now:start)
            return .null
        }
        let limited = try await GroupS03b.run(waiting,gate:gate)
        #expect(limited["status"] == .string("rateLimited") && limited["retryAfter"] == .int(12))
        try await gate.check(UUID(),now:start)
        try await gate.check(generation,now:start + .seconds(12))
        for error in [ServiceTransportError.connection,.timeout] {
            let offline = TrelloAPI(scope:scope,now:F.now) { _,_,_ in throw error }
            let result = try await GroupS03b.run(offline,gate:gate)
            #expect(result["status"] == .string("offline"))
        }
        let restored = try await GroupS03b.run(F.api("cards"),gate:gate)
        #expect(restored["status"] == .string("ok"))
    }
}
