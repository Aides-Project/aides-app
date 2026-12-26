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
        let input = CJ.object(["page":.string("1"),"query":.string("x & y")])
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
