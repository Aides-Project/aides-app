import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN04rSyncTests {
    let row = #"{"id":"a","location":"new","category":"article","title":"private","tags":{},"updated_at":"2026-01-01T00:00:00Z"}"#

    func json(_ value: String) -> ServiceResponse {
        ServiceResponse(status:200,headers:[:],body:Data(value.utf8))
    }

    @Test func routeSeparation() throws {
        let names = Set(EcoN04r.routes.map(\.operation))
        #expect(names == ["readerrefresh","readerstatus","readermove","readerretag","readersave","documents"])
        for route in EcoN04r.routes {
            #expect(route.profile == "reader" && route.origin == "https://readwise.io")
            #expect(route.methods == ["token"])
            if route.action == "create" || route.action == "update" {
                #expect(route.callers == ["view"])
                #expect(route.scopes == ["documents.read","documents.write"])
            } else { #expect(route.scopes == ["documents.read"]) }
            if route.action == "refresh" {
                #expect(route.callers == ["automation"])
                #expect(route.uses == [.storage,.automation,.display])
            }
            if route.operation == "documents" { #expect(route.uses == [.display,.localModel]) }
        }
    }

    @Test func resumesFirstPageAndReconcilesDeletions() async throws {
        let account = UUID()
        var checkpoint = SyncCheckpoint(lock:"isolated",queryVersion:EcoN04r.queryVersion,mode:.delta,selector:"library")
        let first = ReaderClient(generation:account) { command,path,query in
            #expect(path == ["list"] && query == [.init(name:"limit",value:"100")])
            return json(#"{"results":[\#(row)],"count":2,"nextPageCursor":"p2"}"#)
        }
        try checkpoint.accept(try await first.refresh(checkpoint.cursor,now:1000))
        #expect(checkpoint.committed == nil)
        let interruption = ReaderClient(generation:account) { _,_,_ in throw ComponentAdapterError.unavailable }
        let cursor = checkpoint.cursor
        await #expect(throws:ComponentAdapterError.unavailable) { try await interruption.refresh(cursor,now:1001) }
        checkpoint = try JSONDecoder().decode(SyncCheckpoint.self,from:JSONEncoder().encode(checkpoint))
        let second = ReaderClient(generation:account) { _,_,query in
            #expect(query.last == .init(name:"pageCursor",value:"p2"))
            let another = row.replacingOccurrences(of:#""a""#,with:#""b""#)
            return json(#"{"results":[\#(another)],"count":2,"nextPageCursor":null}"#)
        }
        try checkpoint.accept(try await second.refresh(checkpoint.cursor,now:1002))
        try checkpoint.publish()
        #expect(checkpoint.committed?.rows.count == 2)
        #expect(checkpoint.cursor.baseline == "1000:1000")
        let encoded = String(decoding:try JSONEncoder().encode(checkpoint),as:UTF8.self)
        #expect(!encoded.contains("private"))

        let overlap = ReaderClient(generation:account) { _,_,query in
            #expect(query.last == .init(name:"updatedAfter",value:"1970-01-01T00:16:38Z"))
            return json(#"{"results":[\#(row)],"count":1,"nextPageCursor":null}"#)
        }
        try checkpoint.accept(try await overlap.refresh(checkpoint.cursor,now:1003))
        try checkpoint.publish()
        #expect(checkpoint.committed?.rows.count == 2)
        try checkpoint.accept(try await first.refresh(checkpoint.cursor,now:87401))
        #expect(checkpoint.cursor.baseline == nil)
        #expect(checkpoint.committed?.rows.count == 2)
        let empty = ReaderClient(generation:account) { _,_,query in
            #expect(query.count == 1)
            return json(#"{"results":[],"count":0,"nextPageCursor":null}"#)
        }
        try checkpoint.accept(try await empty.refresh(checkpoint.cursor,now:87402))
        try checkpoint.publish()
        #expect(checkpoint.committed?.rows.isEmpty == true)
    }

    @Test func truncatedRoundFailsClosed() async throws {
        let truncated = ReaderClient(generation:UUID()) { _,_,_ in
            json(#"{"results":[],"count":42,"nextPageCursor":null}"#)
        }
        await #expect(throws:ComponentAdapterError.conflict) {
            try await truncated.refresh(.init(baseline:nil,next:nil),now:1000)
        }
    }
}
