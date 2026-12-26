import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum LarkInternational {
    static let resource = "lark.company.folderA"
    static let root = ["bitable","v1","apps","baseA","tables"]
    static let table = root + ["tblA"]
    static let values = ["resource":resource,"file":"baseA","table":"tblA","view":"vewA","field":"fldA"]
    static let file = CJ.object(["token":.string("baseA"),"parent_token":.string("folderA"),
                                 "name":.string("Follow-up"),"type":.string("bitable"),
                                 "url":.string("https://team.larksuite.com/base/baseA")])
    static func api(_ operation: String, _ input: [String:String], caller: String = "view",
                    binding: String = "installed-bound-A", subject: String = "company:ou_self",
                    requestID: UUID = UUID(), send: @escaping LarkAPI.Send) throws -> LarkAPI {
        try LarkAPI(region:.lark,operation:operation,input:.object(input.mapValues(CJ.string)),
                    selector:resource, settings:.object(["resources":.array([.string(resource)])]),
                    subject:subject,binding:binding,caller:caller,requestID:requestID,send:send)
    }

    static func page(_ rows: [CJ], next: String = "") -> CJ {
        .object(["items":.array(rows),"has_more":.bool(!next.isEmpty),"page_token":.string(next)])
    }

    static func record(_ id: String, value: String) -> CJ {
        .object(["record_id":.string(id),"fields":.object([
            "Task":.array([.object(["type":.string("text"),"text":.string(value)])]),
            "Other":.string("unapproved")]),"last_modified_time":.int(1_700_000_000_000)])
    }

    static func get(_ path: [String], _ query: [URLQueryItem], name: String = "Task") throws -> CJ {
        if path == ["authen","v1","user_info"] {
            return .object(["tenant_key":.string("company"),"open_id":.string("ou_self")])
        }
        if path == ["drive","v1","files"] {
            #expect(query.contains(.init(name:"folder_token",value:"folderA")))
            return .object(["files":.array([file]),"has_more":.bool(false)])
        }
        if path == root { return page([.object(["table_id":.string("tblA"),"name":.string("Actions")])]) }
        let view = CJ.object(["view_id":.string("vewA"),"view_name":.string("Open"),"view_type":.string("grid"),
                              "property":.object(["hidden_fields":.array([.string("fldB")])])])
        if path == table + ["views"] { return page([view]) }
        if path == table + ["views","vewA"] { return .object(["view":view]) }
        if path == table + ["fields"] {
            return page([
                .object(["field_id":.string("fldA"),"field_name":.string(name),"type":.int(1)]),
                .object(["field_id":.string("fldB"),"field_name":.string("Other"),"type":.int(1)]),
                .object(["field_id":.string("fldC"),"field_name":.string("Formula"),"type":.int(20)])
            ])
        }
        if path == table + ["records"] {
            #expect(query.contains(.init(name:"view_id",value:"vewA")))
            #expect(query.contains(.init(name:"field_names",value:"[\"Task\"]")))
            #expect(!query.contains { $0.name == "filter" || $0.name == "sort" })
            if query.contains(.init(name:"page_token",value:"cursor1")) {
                return page([record("recB",value:"Review")])
            }
            return page([record("recA",value:"Draft")],next:"cursor1")
        }
        throw ComponentAdapterError.denied
    }

    static func read(_ changes: [String:String] = [:], caller: String = "view",
                     binding: String = "installed-bound-A") async throws -> LarkGrid {
        let context = try api("records",values.merging(changes){ _,value in value },caller:caller,binding:binding) {
            command,path,query in
            guard case .get = command else { throw ComponentAdapterError.denied }
            return try get(path,query)
        }
        try await context.identify()
        let base = try await LarkBase(api:context,file:context.selectedFile("bitable"))
        return try await base.grid(base.selectedTable())
    }
}

struct GroupS06bReadTests {
    typealias F = LarkInternational

    @Test func viewConstrainedProjectionAndPaging() async throws {
        let grid = try await F.read()
        let fields = try grid.fields()
        #expect(fields["items"]?.list.compactMap({ $0["id"]?.stringValue }) == ["fldA","fldC"])
        #expect(fields["items"]?.list.last?["editable"] == .bool(false))
        let first = try await grid.list()
        #expect(first["next"] == .string("2"))
        #expect(first["status"] == .string("partial"))
        #expect(first["items"]?.list.first?["value"] == .string("Draft"))
        let filtered = try await F.read(["page":"2","query":"rev"]).list()
        #expect(filtered["items"]?.list.first?["id"] == .string("recB"))
        #expect(filtered["items"]?.list.first?["link"] == .string("https://team.larksuite.com/base/baseA?table=tblA&view=vewA&record=recB"))
        #expect(try await F.read(["page":"2","query":"zzz"]).list()["status"] == .string("empty"))
        let widget = try await F.read(caller:"widget").list()
        #expect(widget["schema"] == nil)
        #expect(widget["items"]?.list.first?["value"] == nil)
        #expect(widget["items"]?.list.first?["title"] == .string("Draft"))
        #expect(try await F.read(binding:"new-generation").schema != grid.schema)
    }

    @Test func tenancyAndInputIsolation() async throws {
        for scope in ["feishu.company.folderA","lark.other.folderA","lark.company.folderB"] {
            #expect(throws: (any Error).self) {
                try F.api("records",["resource":scope]) { _,_,_ in Issue.record("request outside tenant"); return .null }
            }
        }
        #expect(throws: (any Error).self) {
            try F.api("records",F.values,subject:"other:ou_self") { _,_,_ in Issue.record("wrong user"); return .null }
        }
        for change in [["field":"fldB"],["table":"tblA/../tblB"],["page":"21"],["view":"vewB"]] {
            await #expect(throws: (any Error).self) { try await F.read(change).list() }
        }
        var spoofed = try #require(F.file.objectValue)
        spoofed["url"] = .string("https://team.feishu.cn/base/baseA")
        #expect(throws: (any Error).self) { try LarkFile(.object(spoofed),region:.lark,folder:"folderA") }
        await #expect(throws: (any Error).self) { try await F.read(caller:"agent") }
    }

    @Test func duplicateCursorRejected() async throws {
        let api = try F.api("records",F.values) { _,_,_ in F.page([],next:"repeat") }
        await #expect(throws:ServiceTransportError.pagination) {
            try await api.listing(F.table + ["records"],parameters:[],key:"items",tokenKey:"page_token",count:20) { _,_,_ in false }
        }
    }
}
