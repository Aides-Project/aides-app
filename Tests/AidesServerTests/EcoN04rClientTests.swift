import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor ReaderTransportFixture {
    enum Result: Sendable {
        case response(Int,String)
        case timeout
    }
    var pending: [Result]
    var sent = [String]()
    init(_ replies: [Result]) { pending = replies }
    func send(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> ServiceResponse {
        let verb: String
        switch command {
        case .get: verb = "GET"
        case .post(let data):
            verb = "POST"
            #expect(data == .object(["url":.string("https://example.org/paper")]))
        case .patch(let data):
            verb = "PATCH"
            #expect(data == .object(["location":.string("archive")]) || data == .object(["tags":.array([.string("Alpha")])]))
        default: throw ComponentAdapterError.invalid
        }
        sent.append(verb + " " + path.joined(separator:"/"))
        if verb == "GET" {
            #expect(query == [.init(name:"limit",value:"1"),.init(name:"id",value:"doc")])
        } else { #expect(query.isEmpty) }
        guard !pending.isEmpty else { throw ComponentAdapterError.limit }
        switch pending.removeFirst() {
        case .response(let status,let body):
            return ServiceResponse(status:status,headers:["retry-after":"90"],body:Data(body.utf8))
        case .timeout: throw ComponentAdapterError.unknown
        }
    }
}

struct EcoN04rClientTests {
    let article = #"{"id":"doc","location":"later","category":"article","source_url":"https://example.org/paper","updated_at":"2026-01-01T00:00:00Z","tags":{}}"#
    let ack = #"{"id":"doc","url":"https://read.readwise.io/new/read/doc"}"#
    let account = UUID()
    let save: CJ = .object(["url":.string("https://example.org/paper")])

    private func page(_ row: String) -> ReaderTransportFixture.Result {
        .response(200,#"{"count":1,"results":[\#(row)],"nextPageCursor":null}"#)
    }

    @Test(arguments: [200,201]) func duplicateLinkSave(status: Int) async throws {
        let fixture = ReaderTransportFixture([.response(status,ack),page(article)])
        let client = ReaderClient(generation:account) { try await fixture.send($0,$1,$2) }
        let result = try await client.save(save)
        #expect(result["existing"] == .bool(status == 200))
        #expect(await fixture.sent == ["POST save","GET list"])
    }

    @Test func uncertaintyNeverReplays() async throws {
        let mismatch = article.replacingOccurrences(of:"paper",with:"other")
        for replies: [ReaderTransportFixture.Result] in [[.timeout],[.response(201,ack),page(mismatch)]] {
            let fixture = ReaderTransportFixture(replies)
            let client = ReaderClient(generation:account) { try await fixture.send($0,$1,$2) }
            await #expect(throws: ComponentAdapterError.unknown) { try await client.save(save) }
            #expect(await fixture.sent.filter { $0.hasPrefix("POST") }.count == 1)
        }
    }

    @Test func editsAndStaleVersions() async throws {
        let parsed = try ComponentJSONDocument.decode(Data(article.utf8),path:"fixture")
        let version = try #require(try ReaderDocument(parsed,generation:account)?.version)
        let moved = article.replacingOccurrences(of:"later",with:"archive")
        let tagged = article.replacingOccurrences(of:"{}",with:#"{"a":{"name":"Alpha"}}"#)
        for (name,field,value,updated) in [("readermove","location","archive",moved),("readerretag","tags","Alpha",tagged)] {
            let draft: CJ = .object(["id":.string("doc"),"version":.string(version),field:.string(value)])
            let fixture = ReaderTransportFixture([page(article),.response(200,ack),page(updated),page(updated)])
            let client = ReaderClient(generation:account) { try await fixture.send($0,$1,$2) }
            let result = try await client.update(draft,operation:name)
            #expect(result[field] == .string(value))
            await #expect(throws: ComponentAdapterError.conflict) { try await client.update(draft,operation:name) }
            #expect(await fixture.sent == ["GET list","PATCH update/doc","GET list","GET list"])
        }
    }

    @Test func invalidSubscriptionOrThrottle() async throws {
        for status in [401,402,403,429,503] {
            let fixture = ReaderTransportFixture([.response(status,"{}")])
            let client = ReaderClient(generation:UUID()) { try await fixture.send($0,$1,$2) }
            let error: ComponentAdapterError = status >= 429 ? .unavailable : .denied
            await #expect(throws: error) { try await client.document("doc") }
            if status >= 429 { await #expect(throws:error) { try await client.document("doc") } }
            #expect(await fixture.sent == ["GET list"])
        }
    }
}
