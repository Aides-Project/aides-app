import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Independent provider replies. No credentials, model, account, network or user library.
private actor LearningLibrary {
    var writes = 0

    func exchange(_ command: ServiceCommand, _ path: [String], _ headers: [String:String]) throws -> ServiceResponse {
        #expect(Array(path.prefix(2)) == ["users","71"])
        let version = String(5 + writes)
        let body: String
        switch command {
        case .get where path.suffix(2) == ["collections","ABCD2323"]:
            body = #"{"key":"ABCD2323","version":2,"library":{"id":71,"type":"user"},"data":{"key":"ABCD2323","version":2,"name":"Read next"}}"#
        case .get:
            #expect(path.suffix(2) == ["items","top"])
            let collections = writes == 0 ? #"["EFGH2323"]"# : #"["EFGH2323","ABCD2323"]"#
            body = #"""
                [{"key":"QRST2323","version":\#(version),"library":{"id":71,"type":"user"},
                "data":{"key":"QRST2323","version":\#(version),"title":"Personal title","itemType":"journalArticle",
                "dateModified":"2025-01-02T03:04:05Z","DOI":"10.5555/ECO-Q01","tags":[],"collections":\#(collections)}}]
                """#
        case .patch(let patch):
            #expect(path.suffix(2) == ["items","QRST2323"])
            #expect(headers["If-Unmodified-Since-Version"] == "5")
            #expect(patch == .object(["collections":.array([.string("EFGH2323"),.string("ABCD2323")])]))
            writes += 1
            return .init(status:204,headers:[:],body:Data())
        default:
            Issue.record("Duplicate DOI triggered another write")
            throw ComponentAdapterError.invalid
        }
        return .init(status:200,headers:["last-modified-version":version,"total-results":"1"],body:Data(body.utf8))
    }
}

struct EcoQ01Tests {
    @Test func selectedPaperKeepsProvenanceAndNeedsSeparateCollectionAndReaderChoices() async throws {
        let source = CrossrefClient(contact:nil) { path, _ in
            #expect(path == ["works","10.5555","eco-q01"])
            let reply = #"{"status":"ok","message-type":"work","message":{"DOI":"10.5555/ECO-Q01","title":["Synthetic methods"],"abstract":"DO-NOT-COPY","URL":"https://untrusted.invalid/"}}"#
            return .init(status:200,headers:[:],body:Data(reply.utf8))
        }
        let response = try await source.lookup(.object(["doi":.string("https://doi.org/10.5555/ECO-Q01")]))
        let row = try #require(response["items"]?.list.first)
        let record = try #require(row["record"]?.stringValue)
        let paper = try ComponentJSONDocument.decode(Data(record.utf8),path:"selected")
        #expect(paper["provider"] == .string("Crossref"))
        #expect(!record.contains("DO-NOT-COPY"))
        let url = try #require(paper["url"]?.stringValue)
        #expect(url == "https://doi.org/10.5555/eco-q01")

        let tape = LearningLibrary()
        let add: CJ = .object(["doi":try #require(paper["doi"]),"title":try #require(paper["title"]),
                               "resource":.string("users/71")])
        #expect(throws:ComponentAdapterError.denied) { try ZoteroLibrary("users/72",input:add,writing:true) }
        func scoped(_ input: CJ) throws -> ZoteroAPI {
            let library = try ZoteroLibrary("users/71",input:input,writing:true)
            return ZoteroAPI(library:library,input:input) { cmd,path,_,headers in
                try await tape.exchange(cmd,path,headers)
            }
        }
        let duplicate = try await scoped(add).add(event:UUID())
        #expect(duplicate["status"] == .string("duplicate"))
        #expect(await tape.writes == 0)
        let item = try #require(duplicate["items"]?.list.first)
        let selection: CJ = .object(["resource":.string("users/71"),"id":try #require(item["id"]),
                                     "version":try #require(item["version"]),"collection":.string("ABCD2323")])
        let receipt = try await scoped(selection).edit()
        #expect(receipt["status"] == .string("updated"))
        #expect(receipt["items"]?.list.first?["title"] == .string("Personal title"))
        let stale = try await scoped(selection).edit()
        #expect(stale["status"] == .string("conflict"))
        #expect(await tape.writes == 1)

        let reader = ReaderClient(generation:UUID()) { command,path,_ in
            switch command {
            case .post(let draft):
                #expect(path == ["save"])
                #expect(draft == .object(["url":.string(url)]))
                return .init(status:201,headers:[:],body:Data(#"{"id":"reading01"}"#.utf8))
            case .get:
                #expect(path == ["list"])
                let reply = #"{"count":1,"results":[{"id":"reading01","category":"article","location":"later","updated_at":"2025-02-01T00:00:00Z","source_url":"https://doi.org/10.5555/eco-q01","tags":{},"html":"DO-NOT-COPY"}],"nextPageCursor":null}"#
                return .init(status:200,headers:[:],body:Data(reply.utf8))
            default: throw ComponentAdapterError.invalid
            }
        }
        let saved = try await reader.save(.object(["url":.string(url)]))
        #expect(saved["url"] == .string("https://read.readwise.io/read/reading01"))
        #expect(saved["existing"] == .bool(false))
        #expect(saved["html"] == nil)
    }

    @Test func chosenCompanionEditionAndSelectedHighlightAreDisplayScoped() async throws {
        let service = OpenLibraryClient(contact:nil) { query,_ in
            #expect(query.path == ["works","OL993W","editions.json"])
            let page = #"""
            {"size":2,"links":{"work":"/works/OL993W"},"entries":[
            {"key":"/books/OL993M","type":{"key":"/type/edition"},"works":[{"key":"/works/OL993W"}],"title":"Companion",
             "edition_name":"Second","isbn_10":["0306406152"],"languages":[{"key":"/languages/eng"}],"description":"DO-NOT-COPY"},
            {"key":"/books/OL994M","type":{"key":"/type/edition"},"works":[{"key":"/works/OL993W"}],"title":"Companion",
             "edition_name":"Second","languages":[{"key":"/languages/chi"}]}]}
            """#
            return .init(status:200,headers:["content-type":"application/json"],body:Data(page.utf8))
        }
        let result = try await service.lookup(.object(["mode":.string("editions"),"query":.string("OL993W")]))
        let rows = try #require(result["items"]?.arrayValue)
        #expect(rows.count == 2)
        let english = try #require(rows.first { $0["language"] == .string("eng") })
        #expect(english["isbn"] == .string("0306406152"))
        #expect(english["link"] == .string("https://openlibrary.org/books/OL993M"))
        #expect(english["description"] == nil)
        #expect(EcoN20c.routes.first?.uses == [.display])

        let highlights = ReadwiseV2 { command,path,query in
            guard case .get = command else { throw ComponentAdapterError.denied }
            #expect(path == ["highlights"])
            #expect(query.contains(.init(name:"book_id",value:"9301")))
            let body = #"{"results":[{"id":41,"book_id":9301,"updated":"2025-01-02T00:00:00Z","text":"My synthetic example","location_type":"page","location":8,"note":null,"tags":[],"html":"DO-NOT-COPY"}],"next":null}"#
            return .init(status:200,headers:[:],body:Data(body.utf8))
        }
        let selected = try await highlights.list(.object(["book":.string("9301")]),books:false)
        let line = try #require(selected["items"]?.list.first)
        #expect(line["position"] == .string("page 8"))
        #expect(line["url"] == .string("https://readwise.io/open/41"))
        #expect(line["html"] == nil)
        #expect(EcoN04.routes.first { $0.operation == "highlights" }?.uses == [.display,.localModel])
    }
}
