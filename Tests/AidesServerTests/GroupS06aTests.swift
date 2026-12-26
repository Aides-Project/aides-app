import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum FeishuFixture {
    static let resource = "feishu.tenant.folder"
    static func api(_ operation: String, _ fields: [String:String] = [:], caller: String = "view",
                    resource: String = resource, subject: String = "tenant:ou_123",
                    send: @escaping LarkAPI.Send = { _,_,_ in throw ComponentAdapterError.invalid }) throws -> LarkAPI {
        var input = fields.mapValues(CJ.string)
        input["resource"] = .string(resource)
        return try LarkAPI(region:.feishu,operation:operation,input:.object(input),selector:resource,
            settings:.object(["resources":.array([.string(resource)])]),subject:subject,
            binding:"unit",caller:caller,send:send)
    }

    static func file(_ id: String = "doc", host: String = "org.feishu.cn",
                     folder: String = "folder", type: String = "docx") -> CJ {
        let path = type == "docx" ? "/docx/" : "/base/"
        return .object(["token":.string(id),"parent_token":.string(folder),
                        "type":.string(type),"name":.string("Weekly"),
                        "url":.string("https://" + host + path + id),"owner_id":.string("private")])
    }

    static func files(_ rows: [CJ], next: String? = nil) -> CJ {
        .object(["files":.array(rows),"has_more":.bool(next != nil),"next_page_token":next.map(CJ.string) ?? .null])
    }
}

struct GroupS06aTests {
    typealias F = FeishuFixture

    @Test func tenantAndRegion() async throws {
        for route in LarkRegion.feishu.routes() {
            #expect(route.profile == "feishu" && route.origin == "https://open.feishu.cn")
            #expect(route.methods == ["oauth"] && route.scopes.contains("folder.read"))
            #expect(route.callers == ["view"] && route.uses == [.display])
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
        }
        for invalid in ["lark.tenant.folder","feishu.other.folder","feishu.tenant./dir","feishu.tenant."] {
            #expect(throws: ComponentAdapterError.denied) { try F.api("search",resource:invalid) }
        }
        #expect(throws: ComponentAdapterError.denied) { try F.api("search",subject:"tenant:app") }
        #expect(throws: ComponentAdapterError.denied) { try F.api("search",caller:"agent") }
        #expect(throws: ComponentAdapterError.denied) { try F.api("blocks",caller:"widget") }
        #expect(throws: ComponentAdapterError.denied) { try F.api("blocks",["url":"https://example.org"]) }
        let switched = try F.api("search") { _,path,_ in
            #expect(path == ["authen","v1","user_info"])
            return .object(["tenant_key":.string("tenant"),"open_id":.string("ou_other")])
        }
        await #expect(throws: ComponentAdapterError.denied) { try await switched.identify() }
    }

    @Test func scopedFiles() async throws {
        for host in ["tenant.larksuite.com","feishu.cn.invalid","user@feishu.cn","other.com?q=feishu.cn","a.feishu.cn:443"] {
            #expect(throws: ComponentAdapterError.denied) {
                try LarkFile(F.file(host:host),region:.feishu,folder:"folder")
            }
        }
        #expect(throws: ComponentAdapterError.denied) {
            try LarkFile(F.file(folder:"moved"),region:.feishu,folder:"folder")
        }
        let listing = try F.api("search",["query":"week","page":"2"]) { command,path,query in
            guard case .get = command else { throw ComponentAdapterError.denied }
            #expect(path == ["drive","v1","files"])
            #expect(query.contains(.init(name:"folder_token",value:"folder")))
            if query.contains(.init(name:"page_token",value:"opaque+/=")) {
                return F.files([F.file("table",type:"bitable"),F.file("shortcut",type:"shortcut")])
            }
            return F.files([F.file()],next:"opaque+/=")
        }
        let row = try await listing.search()["items"]?.arrayValue?.first
        #expect(row?["id"] == .string("table") && row?["owner_id"] == nil)
        let absent = try F.api("blocks",["file":"other"]) { _,_,_ in F.files([F.file()]) }
        await #expect(throws: ComponentAdapterError.denied) { try await absent.selectedFile("docx") }
        let cycle = try F.api("search",["page":"3"]) { _,_,_ in F.files([],next:"loop") }
        await #expect(throws: ServiceTransportError.pagination) { try await cycle.search() }
        let over = try F.api("search",["page":"21"])
        await #expect(throws: ComponentAdapterError.invalid) { try await over.search() }
    }

    @Test func columnMetadata() throws {
        let option = CJ.object(["id":.string("opt1"),"name":.string("Ready")])
        func field(_ options: [CJ]) -> CJ {
            .object(["field_id":.string("fldA"),"field_name":.string("State"),"type":.int(3),
                     "property":.object(["options":.array(options)])])
        }
        let column = try LarkColumn(field([option]))
        #expect(column.id == "fldA" && column.type == 3 && column.options == ["opt1":"Ready"])
        #expect(throws: ComponentAdapterError.invalid) { try LarkColumn(field([option,option])) }
        let duplicate = CJ.object(["id":.string("opt2"),"name":.string("Ready")])
        #expect(throws: ComponentAdapterError.invalid) { try LarkColumn(field([option,duplicate])) }
    }
}
