import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN20bTests {
    private static func reply(_ text: String, _ status: Int = 200) -> ServiceResponse {
        .init(status:status, headers:["content-type":"application/json"], body:Data(text.utf8))
    }

    @Test func separateViewOnlyGrantsAndNoFallback() {
        #expect(EcoN20b.routes.count == 6)
        for route in EcoN20b.routes {
            #expect(route.callers == ["view"] && route.uses == [.display])
            #expect(route.origin == "https://books.googleapis.com")
            if route.profile == "googlebooks" {
                #expect(route.operation == "search" && route.methods == ["token"] && route.scopes == ["search"])
                #expect(!route.requiresResource)
            } else {
                #expect(route.profile == "googlebookslibrary" && route.methods == ["oauth"] && route.scopes == ["library"])
                #expect(route.requiresResource == (route.operation != "shelves"))
            }
            #expect((route.action == "update") == ["add","remove"].contains(route.operation))
        }
    }

    @Test func isbnLanguageEditionOrderAndRestrictedPreview() async throws {
        let api = GoogleBooksClient(generation:UUID()) { command,path,params in
            guard case .get = command else { throw ComponentAdapterError.denied }
            #expect(path == ["volumes"])
            #expect(params["q"] == "isbn:9780306406157" && params["langRestrict"] == "en")
            #expect(params["startIndex"] == "10" && params["maxResults"] == "10")
            return Self.reply("""
            {"totalItems":12,"items":[
             {"id":"vol_B","volumeInfo":{"title":"Sample","subtitle":"2nd","authors":["A","B"],"language":"en",
               "publishedDate":"2025","publisher":"Press","industryIdentifiers":[
               {"type":"ISBN_13","identifier":"9780306406157"},{"type":"ISBN_10","identifier":"0306406153"}],
               "previewLink":"https://bad.invalid","description":"do not forward"},
               "accessInfo":{"country":"US","viewability":"NO_PAGES"}},
             {"id":"vol_A","volumeInfo":{"title":"Sample"}}]}
            """)
        }
        let result = try await api.perform("search", .object(["query":.string("ISBN:978-0-306-40615-7"),
                                                             "start":.string("10"), "language":.string("en")]))
        let rows = try #require(result["items"]?.arrayValue)
        #expect(rows.compactMap { $0["volume"]?.text } == ["vol_B","vol_A"])
        let first = try #require(rows.first)
        #expect(first["link"] == .string("https://books.google.com/books?id=vol_B"))
        #expect(first["isbn13"] == .string("9780306406157") && first["isbn10"] == nil)
        #expect(first["authors"] == .string("A, B") && first["subtitle"] == .string("2nd"))
        #expect(first["previewLink"] == nil && first["description"] == nil && first["imageLinks"] == nil)
        #expect(GoogleBooksClient.isbn("0-8044-2957-X") == "080442957X")
    }

    @Test func rejectInvalidInputAndSystemShelvesWithoutNetwork() async {
        let api = GoogleBooksClient(generation:UUID()) { _,_,_ in
            Issue.record("Untrusted input reached transport")
            throw ComponentAdapterError.failed
        }
        for fields: [String:CJ] in [["query":.string("isbn:0306406153")], ["query":.string("x"),"start":.string("-1")],
                                    ["query":.string("x"),"language":.string("en&key=X")],["query":.string("x"),"url":.string("x")]] {
            await #expect(throws:ComponentAdapterError.invalid) { try await api.perform("search",.object(fields)) }
        }
        for id in ["1","5","6","7","8","1000","../2","02"] {
            await #expect(throws:ComponentAdapterError.denied) {
                try await api.perform("review",.object(["resource":.string(id),"volume":.string("vol")]))
            }
        }
    }

    @Test func emptyVsFailureAndOAuthShelfRoute() async throws {
        let input = CJ.object(["resource":.string("2")])
        let api = GoogleBooksClient(generation:UUID()) { _,path,query in
            #expect(path == ["mylibrary","bookshelves","2","volumes"] && query["q"] == nil)
            return Self.reply(#"{"totalItems":0}"#)
        }
        let empty = try await api.perform("volumes",input)
        #expect(empty["items"] == .array([]))
        for status in [200,401,403,429,503] {
            let broken = GoogleBooksClient(generation:UUID()) { _,_,_ in Self.reply(#"{"totalItems":1}"#,status) }
            await #expect(throws:(any Error).self) { try await broken.perform("volumes",input) }
        }
    }

    private actor Shelf {
        var present = false, uncertain = false, truncated = false
        var writes = [String]()
        func failReadback() { uncertain = true }
        func truncate() { truncated = true }
        func response(_ command: ServiceCommand, _ path: [String], _ query: [String:String]) throws -> ServiceResponse {
            let list = ["mylibrary","bookshelves"]
            let summary = #"{"id":2,"title":"To Read","access":"PUBLIC","volumeCount":\#(present ? 1 : 0)}"#
            let target = list + ["2"]
            switch command {
            case .get:
                if path == list { return EcoN20bTests.reply(#"{"items":[\#(summary)]}"#) }
                if path == target { return EcoN20bTests.reply(summary) }
                #expect(path == target + ["volumes"])
                if truncated { return EcoN20bTests.reply(#"{"totalItems":1}"#) }
                return EcoN20bTests.reply(present ? #"{"totalItems":1,"items":[{"id":"v"}]}"# : #"{"totalItems":0}"#)
            case .googleBooksVolume:
                let op = present ? "removeVolume" : "addVolume"
                #expect(path == target + [op] && query == ["volumeId":"v"])
                writes.append(op)
                if !uncertain { present.toggle() }
                return EcoN20bTests.reply("",204)
            default: throw ComponentAdapterError.denied
            }
        }
    }

    @Test func privateLibraryApprovalBindsAccountShelfVisibilityAndRevision() async throws {
        let shelf = Shelf()
        let api = GoogleBooksClient(generation:UUID()) { try await shelf.response($0,$1,$2) }
        let other = GoogleBooksClient(generation:UUID()) { try await shelf.response($0,$1,$2) }
        let listed = try await api.perform("shelves",.object([:]))
        #expect(listed["items"]?.list.first?["visibility"] == .string("PUBLIC"))
        let basis: [String:CJ] = ["resource":.string("2"),"volume":.string("v")]
        func approval() async throws -> CJ {
            let review = try await api.perform("review",.object(basis))
            var data = basis
            for key in ["revision","visibility","shelf"] { data[key] = review[key] }
            return .object(data)
        }
        let add = try await approval()
        await #expect(throws:ComponentAdapterError.conflict) { try await other.perform("add",add) }
        var edited = try #require(add.objectValue)
        edited["visibility"] = .string("PRIVATE")
        let forged = CJ.object(edited)
        await #expect(throws:ComponentAdapterError.conflict) { try await api.perform("add",forged) }
        let receipt = try await api.perform("add",add)
        #expect(receipt["items"]?.list.first?["membership"] == .string("present"))
        await #expect(throws:ComponentAdapterError.conflict) { try await api.perform("add",add) }
        let remove = try await approval()
        await shelf.truncate()
        await #expect(throws:ComponentAdapterError.conflict) { try await api.perform("remove",remove) }
        let writes = await shelf.writes
        #expect(writes == ["addVolume"])
    }

    @Test func verifiedRemovalAndAmbiguousResultDoNotReplay() async throws {
        let shelf = Shelf()
        let api = GoogleBooksClient(generation:UUID()) { try await shelf.response($0,$1,$2) }
        for step in 0..<3 {
            var fields: [String:CJ] = ["resource":.string("2"),"volume":.string("v")]
            let preview = try await api.perform("review", .object(fields))
            for key in ["revision","visibility","shelf"] { fields[key] = preview[key] }
            let input = CJ.object(fields)
            if step == 2 {
                await shelf.failReadback()
                await #expect(throws:ComponentAdapterError.unknown) { try await api.perform("add",input) }
            } else {
                let result = try await api.perform(step == 0 ? "add" : "remove",input)
                #expect(result["items"]?.list.first?["membership"] == .string(step == 0 ? "present" : "absent"))
            }
        }
        let writes = await shelf.writes
        #expect(writes == ["addVolume","removeVolume","addVolume"])
    }
}
