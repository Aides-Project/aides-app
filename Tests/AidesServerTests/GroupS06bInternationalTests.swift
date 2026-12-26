import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor LarkMinutes {
    let doc = ["docx","v1","documents","docA"]
    private(set) var paragraphs = ["Agenda"]
    var didWrite: Bool { paragraphs.count > 1 }

    func block(_ index: Int) -> CJ {
        let text = CJ.object(["text_run":.object(["content":.string(paragraphs[index])])])
        return .object(["block_id":.string("line\(index)"),"block_type":.int(2),
                        "parent_id":.string("docA"),"text":.object(["elements":.array([text])])])
    }

    func send(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> CJ {
        let data: CJ
        let endpoint = try ServiceEndpoint(official:LarkRegion.lark.origin)
        let target = try endpoint.url(segments:["open-apis"] + path,query:query)
        #expect(target.host == "open.larksuite.com")
        let plan = try command.prepare(on:endpoint,path:["open-apis"] + path,action:"update",headers:[:],profile:"lark")
        if path == ["drive","v1","files"] {
            #expect(plan.method == "GET")
            #expect(query.contains(.init(name:"folder_token",value:"folderA")))
            let file = CJ.object(["token":.string("docA"),"name":.string("Minutes"),"type":.string("docx"),
                                  "parent_token":.string("folderA"),"url":.string("https://team.larksuite.com/docx/docA")])
            data = .object(["files":.array([file,LarkInternational.file]),"has_more":.bool(false)])
        } else if path == doc {
            data = .object(["document":.object(["document_id":.string("docA"),
                "title":.string("Minutes"),"revision_id":.int(paragraphs.count)])])
        } else if path.starts(with:doc + ["blocks"]) {
            #expect(query.contains(.init(name:"document_revision_id",value:String(paragraphs.count))))
            if case .post(let body) = command {
                #expect(path == doc + ["blocks","docA","children"])
                #expect(plan.mutating && plan.method == "POST")
                #expect(body["index"] == .int(-1))
                let text = try #require(body["children"]?.list.first?["text"]?["elements"]?.list.first?["text_run"]?["content"]?.stringValue)
                paragraphs.append(text)
                data = .object(["document_revision_id":.int(paragraphs.count),"children":.array([block(paragraphs.count - 1)])])
            } else if path == doc + ["blocks"] {
                data = LarkInternational.page(paragraphs.indices.map(block))
            } else {
                #expect(path == doc + ["blocks","line1"])
                guard didWrite else { throw ComponentAdapterError.invalid }
                data = .object(["block":block(1)])
            }
        } else {
            data = try LarkInternational.get(path,query)
        }
        let raw = try JSONEncoder().encode(CJ.object(["code":.int(0),"data":data]))
        return try LarkRegion.decode(ServiceResponse(status:200,headers:["content-type":"application/json"],body:raw))
    }
}

struct GroupS06bInternationalTests {
    typealias F = LarkInternational

    @Test func searchReadAppendLocateAndRejectChangedRevision() async throws {
        let replay = LarkMinutes()
        let wire: LarkAPI.Send = { try await replay.send($0,$1,$2) }
        let scope = ["resource":F.resource]
        let hits = try await F.api("search",scope.merging(["query":"minutes"]){ $1 },send:wire).read(tables:LarkTables.run)
        #expect(hits["items"]?.list.count == 1)
        #expect(hits["source"] == .string("lark"))
        let token = try #require(hits["items"]?.list.first?["id"]?.stringValue)
        var input = ["resource":F.resource,"file":token]
        let current = try await F.api("blocks",input,send:wire).read(tables:LarkTables.run)
        #expect(current["items"]?.list.first?["title"] == .string("Agenda"))
        var draft = input
        for key in ["version","revision","document"] { draft[key] = current[key]?.stringValue }
        draft["text"] = "行动项"
        let gate = LarkGate()
        let other = try F.api("append",draft,binding:"new-generation",send:wire)
        await #expect(throws:ComponentAdapterError.conflict) { try await gate.write(other,tables:LarkTables.run) }
        #expect(await !replay.didWrite)
        let approval = try F.api("append",draft,send:wire)
        let receipt = try await gate.write(approval,tables:LarkTables.run)
        #expect(receipt["verified"] == .bool(true))
        #expect(receipt["revision"] == .string("2"))
        input["block"] = receipt["id"]?.stringValue
        let located = try await F.api("blocks",input,send:wire).read(tables:LarkTables.run)
        #expect(located["items"]?.list.first?["link"] == .string("https://team.larksuite.com/docx/docA#line1"))
        await #expect(throws:ComponentAdapterError.conflict) { try await gate.write(approval,tables:LarkTables.run) }
        #expect(await replay.paragraphs == ["Agenda","行动项"])
    }

    @Test func readRoutesAndBlankView() async throws {
        let server = LarkMinutes()
        var input = ["resource":F.resource,"file":"baseA"]
        for (operation,key,id) in [("tables","table","tblA"),("views","view","vewA"),("fields","field","fldA")] {
            let call = try F.api(operation,input) { try await server.send($0,$1,$2) }
            let data = try await call.read(tables:LarkTables.run)
            #expect(data["items"]?.list.first?["id"] == .string(id))
            input[key] = id
        }
        let read = try F.api("records",input) { _,path,query in
            if path == F.table + ["records"] { return F.page([]) }
            if path == F.table + ["views","vewA"] {
                return .object(["view":.object(["view_id":.string("vewA"),"view_name":.string("Open"),
                    "view_type":.string("grid"),"property":.object(["hidden_fields":.null])])])
            }
            return try F.get(path,query)
        }
        #expect(try await read.read(tables:LarkTables.run)["status"] == .string("empty"))
    }

    @Test func administratorRevocationAndOutage() async throws {
        for status in [403,429,503] {
            let api = try F.api("records",F.values) { _,_,_ in
                try LarkRegion.decode(ServiceResponse(status:status,headers:["retry-after":"24"],body:Data()))
            }
            if status == 403 {
                await #expect(throws:ComponentAdapterError.denied) { try await api.read(tables:LarkTables.run) }
            } else {
                let limited = try await api.read(tables:LarkTables.run)
                #expect(limited["status"] == .string("rateLimited"))
                #expect(limited["retryAfter"] == .int(24))
            }
        }
        for error in [ServiceTransportError.timeout,.connection] {
            let offline = try F.api("records",F.values) { _,_,_ in throw error }
            #expect(try await offline.read(tables:LarkTables.run)["status"] == .string("offline"))
        }
        let swapped = try F.api("records",F.values) { _,path,_ in
            #expect(path == ["authen","v1","user_info"])
            return .object(["tenant_key":.string("another"),"open_id":.string("ou_self")])
        }
        await #expect(throws:ComponentAdapterError.denied) { try await swapped.read(tables:LarkTables.run) }
    }
}
