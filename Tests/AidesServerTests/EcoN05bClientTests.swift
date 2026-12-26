import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor RaindropRecording {
    var pending: [ServiceResponse]
    var calls = [String]()
    var queries = [[URLQueryItem]]()
    var mutations = [CJ]()

    init(_ pending: [ServiceResponse]) { self.pending = pending }
    func send(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> ServiceResponse {
        let plan = try command.prepare(on: ServiceEndpoint(official:"https://api.raindrop.io/rest/v1"), path:path,
            action:path.count == 1 ? "create" : "update",headers:[:],profile:"raindrop")
        calls.append(plan.method + " " + path.joined(separator:"/"))
        queries.append(query)
        if let body = plan.body {
            #expect(plan.headers["content-type"] == "application/json")
            mutations.append(try ComponentJSONDocument.decode(body,path:"mutation"))
        }
        guard !pending.isEmpty else { throw ComponentAdapterError.unknown }
        return pending.removeFirst()
    }
}

struct EcoN05bClientTests {
    let account = UUID()
    let stamp = "2026-01-01T00:00:00Z"
    let link = "https://example.org/page?x=1#first"

    private func response(_ json: String, status: Int = 200) -> ServiceResponse {
        ServiceResponse(status:status,headers:[:],body:Data(json.utf8))
    }

    private func collection(_ id: Int = 42, level: Int = 4) -> ServiceResponse {
        response(#"{"result":true,"item":{"_id":\#(id),"access":{"level":\#(level)},"public":false,"title":"Study"}}"#)
    }

    private func row(_ id: Int = 9, parent: Int = 42, tag: String = "study") -> String {
        #"""
        {"_id":\#(id),"link":"\#(link)","collection":{"$id":\#(parent)},"title":"Title","lastUpdate":"\#(stamp)",
         "tags":["\#(tag)"],"note":"private","highlights":[{"_id":"abc","text":"excerpt","created":"\#(stamp)","note":"hidden"}]}
        """#
    }

    private func item(_ value: String) -> ServiceResponse {
        response(#"{"result":true,"item":\#(value)}"#)
    }

    private func observed(_ account: UUID) throws -> [String:CJ] {
        let raw = try ComponentJSONDocument.decode(Data(row().utf8), path:"observation")
        let seen = try RaindropBookmark(raw,collection:42,generation:account)
        return ["id":.string("9"),"version":.string(seen.version),"resource":.string("42")]
    }

    private func recorder(_ replies: [ServiceResponse]) -> (RaindropClient,RaindropRecording) {
        let recording = RaindropRecording(replies)
        let api = RaindropClient(generation:account) { try await recording.send($0,$1,$2) }
        return (api,recording)
    }

    @Test func scopedPagingAndUntrustedLinks() async throws {
        let rows = (1...5).map { row($0) }.joined(separator:",")
            .replacingOccurrences(of: #""_id":2,"link":"https:"# ,with:#""_id":2,"link":"javascript:"#)
        let (client,record) = recorder([collection(),response(#"{"result":true,"items":[\#(rows)],"count":13}"#)])
        let input = CJ.object(["page":.string("1"),"search":.string("x & y")])
        let results = try await client.browse(input,collection:42)
        #expect(results["next"] == .string("2"))
        #expect(results["skipped"] == .int(1))
        #expect(results["items"]?.arrayValue?.count == 4)
        #expect(await record.calls == ["GET collection/42","GET raindrops/42"])
        let expected = [URLQueryItem(name:"page",value:"1"),.init(name:"perpage",value:"5"),
                        .init(name:"nested",value:"false"),.init(name:"search",value:"x & y")]
        #expect(await record.queries.last == expected)
    }

    @Test func ownedCollectionAndIdentityRequired() async throws {
        for denied in [collection(43),collection(42,level:3),
                       response(#"{"result":true,"item":{"_id":42,"access":{"level":4},"public":true}}"#),
                       response(#"{"result":true,"item":{"_id":42,"access":{"level":4},"public":false,"collaborators":{}}}"#)] {
            let (api,record) = recorder([denied])
            await #expect(throws: ComponentAdapterError.denied) { try await api.browse(.object([:]),collection:42) }
            #expect(await record.calls == ["GET collection/42"])
        }
        let other = row(7,parent:43)
        let (api,_) = recorder([collection(),response(#"{"result":true,"items":[\#(other)]}"#)])
        await #expect(throws: ComponentAdapterError.denied) { try await api.browse(.object([:]),collection:42) }
    }

    @Test func scopeOneExcerptAndDetectStaleAccounts() async throws {
        let (api,record) = recorder([collection(),item(row()),collection(),item(row())])
        let input = CJ.object(try observed(account))
        let result = try await api.highlights(input,collection:42)
        let excerpt = try #require(result["items"]?.arrayValue?.first)
        #expect(excerpt["text"] == .string("excerpt"))
        #expect(excerpt["note"] == nil)
        let stale = CJ.object(try observed(UUID()))
        await #expect(throws: ComponentAdapterError.conflict) { try await api.highlights(stale,collection:42) }
        #expect(await record.calls == ["GET collection/42","GET raindrop/9","GET collection/42","GET raindrop/9"])
    }

    @Test func malformedPagesAndRemoteErrorsStop() async throws {
        for bad in [#"{"result":false,"items":[]}"#, #"{"result":true,"items":[],"items":[]}"#,
                    #"{"result":true,"items":[\#(row()),\#(row())]}"#] {
            let (api,_) = recorder([collection(),response(bad)])
            await #expect(throws: ComponentAdapterError.invalid) { try await api.browse(.object([:]),collection:42) }
        }
        for (status,error): (Int,ComponentAdapterError) in [(401,.denied),(403,.denied),(429,.unavailable),(503,.unavailable),(500,.failed)] {
            let (api,record) = recorder([response("{}",status:status)])
            await #expect(throws: error) { try await api.browse(.object([:]),collection:42) }
            #expect(await record.calls.count == 1)
        }
    }
}

extension EcoN05bClientTests {
    @Test func grantsAndBothCollectionsMustAllowDisplay() throws {
        for route in EcoN05b.routes {
            #expect(route.callers == ["view"])
            #expect(route.uses == [.display])
            #expect(route.methods == ["token"])
            #expect(route.scopes.contains("bookmarks.read"))
            #expect(route.scopes.contains("highlights.read") == (route.operation == "highlights"))
            #expect(route.scopes.contains("bookmarks.write") == (route.action != "read"))
        }
        let route = try #require(EcoN05b.routes.first { $0.operation == "move" })
        let input = CJ.object(["resource":.string("42"),"destination":.string("43")])
        let roots = CJ.array([.string("42"),.string("43")])
        let ok = CJ.object(["resources":roots])
        #expect(try EcoN05b.selected(route,input:input,selector:"42",settings:ok) == 42)
        let locked = CJ.object(["resources":roots,"resourcePurposes":.object(["42":.array([.string("display")])])])
        for settings in [locked,.object(["resources":.array([.string("42")])]),.object(["resources":roots,"dataPurposes":.array([])])] {
            #expect(throws: ComponentAdapterError.denied) { try EcoN05b.selected(route,input:input,selector:"42",settings:settings) }
        }
        #expect(throws: ComponentAdapterError.denied) { try EcoN05b.selected(route,input:input,selector:"43",settings:ok) }
    }

    private var saveInput: CJ {
        .object(["title":.string("Title"),"tags":.string("study"),"link":.string(link),"resource":.string("42")])
    }

    @Test func saveOnlyOnceAndVerifyOriginalAddress() async throws {
        let (api,record) = recorder([collection(), item(row()),item(row())])
        let result = try await api.change("save",input:saveInput,collection:42)
        #expect(result["items"]?.arrayValue?.first?["link"] == .string(link))
        #expect(await record.calls == ["GET collection/42","POST raindrop","GET raindrop/9"])
        let expected: CJ = .object(["link":.string(link),"title":.string("Title"),
                                    "tags":.array([.string("study")]),"collection":.object(["$id":.int(42)])])
        #expect(await record.mutations == [expected])
    }

    @Test func preciseMoveAndTagWrites() async throws {
        let before = try observed(account)
        let newHome = item(row(parent:43))
        let (moving,moves) = recorder([collection(43),collection(),item(row()),newHome,newHome])
        var move = before
        move["destination"] = .string("43")
        let result = try await moving.change("move",input:.object(move),collection:42)
        #expect(result["items"]?.arrayValue?.first?["collection"] == .string("43"))
        #expect(await moves.mutations == [.object(["collection":.object(["$id":.int(43)])])])
        let updated = item(row(tag:"books"))
        let (tagging,tags) = recorder([collection(),item(row()),updated,updated])
        var change = before
        change["tags"] = .string("books")
        _ = try await tagging.change("retag",input:.object(change),collection:42)
        #expect(await tags.mutations == [.object(["tags":.array([.string("books")])])])
        #expect(await tags.calls == ["GET collection/42","GET raindrop/9","PUT raindrop/9","GET raindrop/9"])
    }

    @Test func staleAndUnknownNeverReplay() async throws {
        var stale = try observed(UUID())
        stale["tags"] = .string("")
        let draft = CJ.object(stale)
        let (client,recording) = recorder([collection(),item(row())])
        await #expect(throws: ComponentAdapterError.conflict) { try await client.change("retag",input:draft,collection:42) }
        #expect(await recording.mutations.isEmpty)
        let mismatch = item(row().replacingOccurrences(of:"#first",with:"#second"))
        for replies in [[collection()], [collection(),item(row())], [collection(),item(row()),mismatch],
                         [collection(),item(row()),response("{}",status:403)]] {
            let (api,record) = recorder(replies)
            await #expect(throws: ComponentAdapterError.unknown) { try await api.change("save",input:saveInput,collection:42) }
            #expect(await record.mutations.count == 1)
        }
    }
}

extension EcoN05bClientTests {
    @Test func blankSearchUsesCollectionOnly() async throws {
        let (api,record) = recorder([collection(),response(#"{"result":true,"items":[],"count":0}"#)])
        let input: CJ = .object(["resource":.string("42"),"search":.string(""),"page":.string("")])
        let result = try await api.browse(input,collection:42)
        #expect(result["items"] == .array([]))
        #expect(result["next"] == .string(""))
        let query = await record.queries.last
        #expect(query?.map(\.name) == ["page","perpage","nested"])
    }
}
