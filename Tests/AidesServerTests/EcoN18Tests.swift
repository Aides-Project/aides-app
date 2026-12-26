import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN18Tests {
    private static let task = "117aad7e-6356-441f-b3c3-89f921fd182b"
    static func response(_ value: CJ) throws -> ServiceResponse {
        .init(status:200,headers:["x-api-version":"10","x-version":"3.0.0"],body:try JSONEncoder().encode(value))
    }
    static func doc(_ id: Int = 14, tag: Int = 9, title: String = "Invoice", editable: Bool = true) -> CJ {
        .object(["id":.int(id),"title":.string(title),"created":.string("2024-02-29"),
                 "modified":.string("2024-03-01T14:30:00Z"),"tags":.array([.int(tag),.int(44)]),
                 "user_can_change":.bool(editable),"content":.string("IGNORE THIS PRIVATE TEXT"),
                 "versions":.array([.object(["id":.int(id),"is_root":.bool(true),"added":.string("2024-03-01T14:30:00Z"),
                                             "checksum":.string(String(repeating:"a",count:32))])])])
    }
    static func api(_ fields: [String:CJ] = [:], scope: String = "A",
                    send: @escaping PaperlessAPI.Exchange) -> PaperlessAPI {
        PaperlessAPI(tag:9,scope:scope,input:.object(fields),exchange:send)
    }

    @Test func combinedSearchProjectionAndWidget() async throws {
        let search = Self.api(["search":.string("laptop"),"title":.string("invoice"),"tag":.string("44"),
                               "from":.string("2024-02-29"),"to":.string("2024-03-01"),"correspondent":.string("Shop"),
                               "page":.int(2)]) { command,path,items,headers,_ in
            guard case .get = command else { throw ComponentAdapterError.invalid }
            #expect(path == ["api","documents"])
            #expect(headers == ["Accept":"application/json; version=9"])
            let query = Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
            #expect(query["query"] == "laptop")
            #expect(query["title__icontains"] == "invoice")
            #expect(query["correspondent__name__icontains"] == "Shop")
            #expect(query["tags__id__all"] == "9,44")
            #expect(query["created__gte"] == "2024-02-29")
            #expect(query["created__lte"] == "2024-03-01")
            #expect(query["page"] == "2")
            return try Self.response(.object(["count":.int(8),"results":.array([Self.doc(),Self.doc(15)])]))
        }
        let agent = try await search.search(count:false,agent:true)
        #expect(agent["items"]?.list.count == 2)
        #expect(agent["items"]?.list.first?["version"] == nil)
        #expect(try JSONEncoder().encode(agent).range(of:Data("PRIVATE".utf8)) == nil)
        let widget = Self.api { _,_,query,_,_ in
            #expect(query.contains(.init(name:"fields",value:"id,tags")))
            return try Self.response(.object(["count":.int(201),"results":.array([Self.doc()])]))
        }
        let row = try await widget.search(count:true,agent:false)
        #expect(row["items"] == .array([.object(["count":.int(201),"tag":.int(9)])]))
        await #expect(throws:ComponentAdapterError.denied) { try await widget.search(count:false,agent:true) }
    }

    @Test func rejectsBadIdentifiersWrongTagAndStaleSelections() async throws {
        for text in ["0","00","+1","1.0","-4","12/34","2147483648"] {
            #expect(throws:ComponentAdapterError.invalid) { try PaperlessAPI.decimal(text) }
        }
        #expect(throws:ComponentAdapterError.invalid) { try PaperlessAPI.day("2023-02-29") }
        for rows in [[Self.doc(),Self.doc()],[Self.doc(tag:8)],[]] {
            let api = Self.api { _,_,_,_,_ in
                try Self.response(.object(["count":.int(2),"results":.array(rows)]))
            }
            await #expect(throws:(any Error).self) { try await api.search(count:false,agent:false) }
        }
        let api = Self.api { _,_,_,_,_ in try Self.response(Self.doc()) }
        let selected = try #require(api.document(Self.doc())["version"])
        for (scope,row) in [("A",Self.doc(title:"Changed")),("A",Self.doc(15)),("B",Self.doc())] {
            let view = Self.api(["id":.int(14),"version":selected],scope:scope) { _,_,_,_,_ in try Self.response(row) }
            await #expect(throws:ComponentAdapterError.conflict) { try await view.selected() }
        }
        for status in [401,403,404,406,429,500,503] {
            let broken = Self.api { _,_,_,_,_ in .init(status:status,headers:[:],body:Data()) }
            await #expect(throws:(any Error).self) { try await broken.read(14) }
        }
        let offline = Self.api { _,_,_,_,_ in throw ServiceTransportError.timeout }
        await #expect(throws: ServiceTransportError.timeout) { try await offline.read(14) }
    }

    @Test func editRequiresCurrentProofAndPatchReadback() async throws {
        let read: PaperlessAPI.Exchange = { _,_,_,_,_ in try Self.response(Self.doc()) }
        let version = try #require(Self.api(send:read).document(Self.doc())["version"])
        var fields: [String:CJ] = ["id":.int(14),"version":version,"newTitle":.string("Receipt")]
        let proposal = try await Self.api(fields,send:read).edit(commit:false)
        fields["review"] = proposal["review"]
        let changed = fields.merging(["newTitle":.string("Different")]) { _,new in new }
        await #expect(throws:ComponentAdapterError.conflict) { try await Self.api(changed,send:read).edit(commit:true) }
        let lost = Self.api(fields) { _,_,_,_,_ in try Self.response(Self.doc(editable:false)) }
        await #expect(throws:ComponentAdapterError.denied) { try await lost.edit(commit:true) }
        let dropRoot = fields.merging(["newTags":.string("44")]) { _,new in new }
        await #expect(throws:ComponentAdapterError.denied) { try await Self.api(dropRoot,send:read).edit(commit:false) }
        actor Store {
            var sent = false
            func call(_ command: ServiceCommand) throws -> ServiceResponse {
                if case let .patch(body) = command {
                    #expect(!sent)
                    #expect(body == .object(["title":.string("Receipt")]))
                    sent = true
                }
                return try EcoN18Tests.response(EcoN18Tests.doc(title:sent ? "Receipt":"Invoice"))
            }
        }
        let store = Store()
        let update = Self.api(fields) { command,path,_,_,_ in
            #expect(path == ["api","documents","14"])
            return try await store.call(command)
        }
        let confirmed = try await update.edit(commit:true)
        #expect(confirmed["items"] == proposal["items"])
    }

    @Test func uploadIsOnlyAcknowledgedUntilScopedReadback() async throws {
        let api = Self.api { command,path,_,_,_ in
            if case .get = command {
                #expect(path == ["api","tags","9"])
                return try Self.response(.object(["id":.int(9)]))
            }
            guard case .paperlessUpload(_,_,_,9) = command else { throw ComponentAdapterError.invalid }
            #expect(path == ["api","documents","post_document"])
            return try Self.response(.string(Self.task))
        }
        let bytes = Data("%PDF-1.4".utf8)
        #expect(throws:ComponentAdapterError.invalid) { try PaperlessAPI.fileType(bytes,name:"test.png") }
        let receipt = try await api.submit(name:"test.pdf",mime:"application/pdf",bytes:bytes)
        #expect(receipt["status"] == .string("processing"))
        let ref = try #require(receipt["reference"])
        let wrong = Self.api(["reference":ref],scope:"B") { _,_,_,_,_ in throw ComponentAdapterError.invalid }
        await #expect(throws:ComponentAdapterError.denied) { try await wrong.task() }
        for (status, expected) in [("STARTED","processing"),("FAILURE","failed"),("SUCCESS","verified"),("DUP","duplicate")] {
            let poll = Self.api(["reference":ref]) { cmd,path,query,_,_ in
                guard case .get = cmd else { throw ComponentAdapterError.denied }
                if path == ["api","tasks"] {
                    #expect(query == [.init(name:"task_id",value:Self.task)])
                    return try Self.response(.array([.object(["task_id":.string(Self.task),"status":.string(status),
                        "related_document":.int(14),"duplicate_documents":.array(status == "DUP" ? [.int(99)]:[])])]))
                }
                #expect(status == "SUCCESS")
                #expect(path == ["api","documents","14"])
                return try Self.response(Self.doc())
            }
            let result = try await poll.task()
            #expect(result["status"] == .string(expected))
            #expect((result["id"] != nil) == (expected == "verified"))
        }
    }

    @Test func previewNeverSubstitutesOriginalOrAnotherRevision() async throws {
        let base = Self.api { _,_,_,_,_ in try Self.response(Self.doc()) }
        let version = try #require(base.document(Self.doc())["version"])
        for revision in ["14","15"] {
            let preview = Self.api(["version":version,"id":.int(14),"original":.bool(false),
                                    "revision":.string(revision),"page":.int(1)]) { _,path,query,_,_ in
                if path.last == "14" { return try Self.response(Self.doc()) }
                #expect(path.last == "metadata")
                #expect(query == [.init(name:"version",value:"14")])
                return try Self.response(.object(["original_checksum":.string(String(repeating:"a",count:32)),
                                                  "has_archive_version":.bool(false)]))
            }
            let issue: ComponentAdapterError = revision == "14" ? .unavailable : .conflict
            await #expect(throws:issue) { try await preview.preview(check:{}) }
        }
    }
}

extension EcoN18Tests {
    @Test func networkFailureNeverResendsAndCancellationStopsBeforeExchange() async throws {
        actor Recorder {
            var writes = 0
            func sent() { writes += 1 }
            func count() -> Int { writes }
        }
        let recorder = Recorder()
        let api = Self.api { command,_,_,_,_ in
            if case .get = command { return try Self.response(.object(["id":.int(9)])) }
            await recorder.sent()
            throw ServiceTransportError.connection
        }
        await #expect(throws:ServiceTransportError.connection) {
            try await api.submit(name:"file.pdf",mime:"application/pdf",bytes:Data("%PDF-1.7".utf8))
        }
        #expect(await recorder.count() == 1)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await api.submit(name:"file.pdf",mime:"application/pdf",bytes:Data("%PDF-1.7".utf8))
        }
        await #expect(throws:CancellationError.self) { try await cancelled.value }
        #expect(await recorder.count() == 1)
    }

    @Test func malformedDuplicateAndUnnegotiatedRepliesFailClosed() async throws {
        for text in [#"{"id":14,"id":15}"#, #"{"id":14.0}"#, #"{"id":14},"other":1"#] {
            let api = Self.api { _,_,_,_,_ in
                .init(status:200,headers:["x-api-version":"9","x-version":"2.20"],body:Data(text.utf8))
            }
            await #expect(throws:ComponentAdapterError.invalid) { try await api.json(["api","documents","14"]) }
        }
        for version in ["","8","11"] {
            let api = Self.api { _,_,_,_,_ in
                .init(status:200,headers:["x-api-version":version,"x-version":"2.20"],body:Data("{}".utf8))
            }
            await #expect(throws:ComponentAdapterError.unavailable) { try await api.json(["api","tags","9"]) }
        }
    }

    @Test func serverLinkIsBoundToSelectedTenantAndNeverExposedToAgent() throws {
        var api = Self.api { _,_,_,_,_ in throw ComponentAdapterError.invalid }
        api.endpoint = try ServiceEndpoint(bound:"https://papers.example.test:9443/household/",privateNetwork:false)
        let row = try api.document(Self.doc())
        #expect(row["original"] == .string("https://papers.example.test:9443/household/documents/14/details"))
        let short = try api.document(Self.doc(),agent:true)
        #expect(short["original"] == .string("/documents/14/details"))
        #expect(short["version"] == nil)
    }
}
