import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN02ReadTests {
    static func row(_ key: String = "ABCD2345", version: Int = 3, title: String = "Paper",
                    collections: [String] = [], deleted: Bool = false, doi: String = "10.1234/EX") -> CJ {
        var data: [String:CJ] = ["key":.string(key),"version":.int(version),"title":.string(title),
            "dateModified":.string("2026-02-03T00:12:00Z"),"DOI":.string(doi),
            "tags":.array([]),"collections":.array(collections.map(CJ.string)),"itemType":.string("journalArticle")]
        if deleted { data["deleted"] = .int(1) }
        return .object(["key":.string(key),"version":.int(version),"library":.object(["id":.int(17),"type":.string("user")]),
                        "data":.object(data),"bib":.string("<div>Paper. <i>Journal.</i></div>")])
    }

    static func response(_ data: CJ, version: Int = 3, total: Int = 1) throws -> ServiceResponse {
        .init(status:200,headers:["last-modified-version":String(version),"total-results":String(total)],
              body:try JSONEncoder().encode(data))
    }

    static func api(_ fields: [String:CJ], send: @escaping ZoteroAPI.Exchange) throws -> ZoteroAPI {
        let input = CJ.object(fields)
        return ZoteroAPI(library:try ZoteroLibrary("users/17",input:input,writing:false),input:input,exchange:send)
    }

    @Test func scopedCitationAndDOI() async throws {
        let service = try Self.api(["id":.string("ABCD2345"),"style":.string("apa"),"doi":.string("doi:10.1234/ex")]) {
            command, path, query, headers in
            guard case .get = command else { throw ComponentAdapterError.denied }
            #expect(path == ["users","17","items","top"])
            #expect(headers.isEmpty)
            let fields = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
            #expect(fields["itemType"] == ZoteroAPI.books)
            #expect(fields["qmode"] == nil)
            if fields["style"] != nil {
                #expect(fields["style"] == "apa")
                #expect(fields["include"] == "data,bib")
                #expect(fields["itemKey"] == "ABCD2345")
                return try Self.response(.array([Self.row()]))
            }
            return try Self.response(.array([Self.row(),Self.row("ABCD2346",doi:"10.1234/other")]),total:2)
        }
        let cited = try await service.cite()
        #expect(cited["items"]?.list.first?["citation"] == .string("Paper. Journal."))
        let found = try await service.search(widget:false)
        #expect(found["items"]?.list.count == 1)
        #expect(found["items"]?.list.first?["id"] == .string("ABCD2345"))
    }

    @Test func refusesDuplicateKeysWrongScopeAndShortPages() async throws {
        let malformed = ServiceResponse(status:200,headers:[:],body:Data(#"[{"key":1,"key":2}]"#.utf8))
        #expect(throws: ComponentAdapterError.invalid) { try ZoteroAPI.decode(malformed) }
        let library = try ZoteroLibrary("users/29",input:.object([:]),writing:false)
        #expect(throws: ComponentAdapterError.denied) { try library.validate(Self.row()) }
        let api = try Self.api([:]) { _,_,_,_ in try Self.response(.array([])) }
        await #expect(throws: ComponentAdapterError.invalid) { try await api.search(widget:false) }
        for status in [401,403,429,500,503] {
            let failed = try Self.api([:]) { _,_,_,_ in ServiceResponse(status:status,headers:[:],body:Data()) }
            await #expect(throws: (any Error).self) { try await failed.search(widget:false) }
        }
    }
}
