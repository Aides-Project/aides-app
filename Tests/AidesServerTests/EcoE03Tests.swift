import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor OneNoteFixture {
    var writes = 0
    var calls = [[String]]()
    var query = [URLQueryItem]()
    let role: String
    let parent: String
    let lost: Bool
    var html = "<p id='p:{33f8a242-7c33-4bb2-90c5-8425a68cc5bf}{40}'>Earlier</p><img />"

    init(role: String = "Owner", parent: String = "book", lost: Bool = false) {
        self.role = role
        self.parent = parent
        self.lost = lost
    }

    nonisolated func api(_ identity: String = "tenant-account-binding") -> OneNoteAPI {
        OneNoteAPI(root:"book",identity:identity,write:true) { command,path,query,content in
            try await self.reply(command,path,query,content)
        }
    }

    func reply(_ command: ServiceCommand, _ path: [String], _ items: [URLQueryItem], _ content: Bool) throws -> ServiceResponse {
        calls.append(path)
        query = items
        func answer(_ body: String, _ status: Int = 200) -> ServiceResponse {
            ServiceResponse(status:status,headers:[:],body:Data(body.utf8))
        }
        switch command {
        case .get:
            switch path {
            case ["notebooks","book"]:
                return answer(#"{"id":"book","displayName":"Work","userRole":"\#(role)","isShared":true}"#)
            case ["sections","sec"]:
                return answer(#"{"id":"sec","displayName":"Team","lastModifiedDateTime":"2026-01-02T03:04:05Z","parentNotebook":{"id":"\#(parent)"}}"#)
            case ["sections","sec","pages"]:
                return answer(#"{"value":[{"id":"one","title":"Meeting","parentSection":{"id":"sec"}},{"id":"two","title":"Meeting","parentSection":{"id":"sec"}}],"@odata.nextLink":"https://invalid.example/never"}"#)
            case ["pages","one"],["pages","new"]:
                return answer(#"{"id":"\#(path[1])","title":"Meeting","lastModifiedDateTime":"2026-02-02T03:04:05Z","parentSection":{"id":"sec"},"parentNotebook":{"id":"book"}}"#)
            case ["pages","one","content"],["pages","new","content"]:
                guard content, items == [.init(name:"includeIDs",value:"true")] else { throw ComponentAdapterError.invalid }
                return answer("<html><body><div>\(html)</div></body></html>")
            default: throw ComponentAdapterError.invalid
            }
        case .oneNoteCreate(let title,let text):
            guard path == ["sections","sec","pages"], title == "Meeting", text == "Minutes" else { throw ComponentAdapterError.invalid }
            writes += 1
            html = "<p>Minutes</p>"
            return answer(#"{"id":"new"}"#,201)
        case .oneNotePatch(let target,let text):
            guard path == ["pages","one","content"], text == "Minutes" else { throw ComponentAdapterError.invalid }
            writes += 1
            if lost { throw ComponentAdapterError.unknown }
            if target == "body" { html += "<p>Minutes</p>" }
            else if target == "p:{33f8a242-7c33-4bb2-90c5-8425a68cc5bf}{40}" { html = "<p>Minutes</p><img />" }
            else { throw ComponentAdapterError.invalid }
            return answer("",204)
        default: throw ComponentAdapterError.invalid
        }
    }
}

struct EcoE03Tests {
    private let base: CJ = .object(["resource":.string("book"),"section":.string("sec"),"page":.string("one")])
    private func draft(_ version: CJ?, _ op: String) -> CJ {
        var row = base.objectValue ?? [:]
        row["version"] = version
        row["title"] = .string("Meeting")
        row["text"] = .string("Minutes")
        if op == "create" { row.removeValue(forKey:"page") }
        if op == "replace" {
            row["ordinal"] = .string("0")
            row["previous"] = .string("Earlier")
        }
        return .object(row)
    }

    private func reviewed(_ api: OneNoteAPI, _ input: CJ, _ operation: String) async throws -> CJ {
        var row = input.objectValue ?? [:]
        row["change"] = .string(operation)
        let preview = try await api.execute("preview",.object(row))
        row.removeValue(forKey:"change")
        row["review"] = preview["review"]
        return .object(row)
    }

    @Test func boundPageSelectionAndEscapedSearch() async throws {
        let fixture = OneNoteFixture()
        let api = fixture.api()
        let result = try await api.execute("pages",.object(["resource":.string("book"),"section":.string("sec"),
                                                          "offset":.string("16"),"search":.string("O'Brien")]))
        #expect(result["items"]?.list.map { $0["id"]?.text } == ["one","two"])
        #expect(result["next"] == .string("18"))
        let query = await fixture.query
        #expect(query.contains(.init(name:"$filter",value:"contains(tolower(title),'o''brien')")))
        #expect(query.contains(.init(name:"$skip",value:"16")))
        #expect(await fixture.calls.count == 3)
        let other = OneNoteFixture(parent:"elsewhere")
        await #expect(throws: (any Error).self) { try await other.api().execute("read",base) }
        #expect(await other.calls.count == 2)
    }

    @Test func mutationReadbackAndStaleReplay() async throws {
        for op in ["create","append","replace"] {
            let fixture = OneNoteFixture()
            let api = fixture.api()
            let info = try await api.execute(op == "create" ? "pages":"read",base)
            let request = try await reviewed(api,draft(info["version"],op),op)
            await #expect(throws: (any Error).self) { try await api.execute(op,draft(info["version"],op)) }
            await #expect(throws: (any Error).self) { try await fixture.api("changed-grant").execute(op,request) }
            #expect(await fixture.writes == 0)
            let result = try await api.execute(op,request)
            #expect(result["readBack"] == .bool(true))
            #expect(result["id"] == .string(op == "create" ? "new":"one"))
            if op != "create" { await #expect(throws: (any Error).self) { try await api.execute(op,request) } }
            #expect(await fixture.writes == 1)
        }
    }

    @Test func readOnlyAndUnknownOutcomeDoNotRetry() async throws {
        for role in ["Reader","Owner"] {
            let fixture = OneNoteFixture(role:role,lost:true)
            let api = fixture.api()
            let page = try await api.execute("read",base)
            let proposed = draft(page["version"],"append")
            let request = role == "Reader" ? proposed : try await reviewed(api,proposed,"append")
            await #expect(throws: (any Error).self) { try await api.execute("append",request) }
            #expect(await fixture.writes == (role == "Reader" ? 0:1))
        }
    }

    @Test func errorsNeverBecomeEmptyResults() throws {
        for status in [401,403,404,409,412,429,500,503,207,202] {
            let response = ServiceResponse(status:status,headers:[:],body:Data("{}".utf8))
            #expect(throws: (any Error).self) { try OneNoteAPI.json(response) }
        }
        for malformed in ["null","[]","{",#"{"error":{"message":"invalid"}}"#] {
            #expect(throws: (any Error).self) {
                try OneNoteAPI.json(.init(status:200,headers:[:],body:Data(malformed.utf8)))
            }
        }
    }
}
