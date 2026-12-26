import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor LarkOptionTable {
    typealias F = LarkInternational
    let region: LarkRegion
    let kind: Int
    let key: String
    let label: String
    var stored: CJ?
    var updates = 0

    init(_ region: LarkRegion, _ kind: Int, key: String = "optB", label: String = "已完成=Done") {
        self.region = region
        self.kind = kind
        self.key = key
        self.label = label
    }

    func perform(_ op: String, _ changes: [String:String] = [:]) async throws -> CJ {
        let resource = region.rawValue + ".company.folderA"
        var input = F.values
        input["resource"] = resource
        if op == "fields" { input["field"] = nil }
        input.merge(changes) { _,value in value }
        let api = try LarkAPI(region:region,operation:op,input:.object(input.mapValues(CJ.string)),
                              selector:resource,settings:.object(["resources":.array([.string(resource)])]),
                              subject:"company:ou_self",binding:"install",caller:"view") {
            try await self.reply($0,$1,$2)
        }
        return try await api.perform(tables:LarkTables.run)
    }

    private func reply(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> CJ {
        let records = F.table + ["records"]
        let endpoint = try ServiceEndpoint(official:region.origin)
        let target = try endpoint.url(segments:["open-apis"] + path,query:query)
        #expect(target.host == "open." + region.domain)
        let data: CJ
        switch command {
        case .get:
            if path == ["drive","v1","files"] {
                var file = try #require(F.file.objectValue)
                file["url"] = .string("https://team." + region.domain + "/base/baseA")
                data = .object(["files":.array([.object(file)]),"has_more":.bool(false)])
            } else if path == F.table + ["fields"] {
                let options = CJ.array([.object(["id":.string(key),"name":.string(label)]),
                                        .object(["id":.string("optA"),"name":.string("Review")])])
                let field = CJ.object(["field_id":.string("fldA"),"field_name":.string("Status"),
                                       "type":.int(kind),"property":.object(["options":options])])
                data = F.page([field])
            } else if path == records || path == records + ["recA"] {
                let old: CJ = kind == 3 ? .string("Review") : .array([.string("Review")])
                let row = CJ.object(["record_id":.string("recA"),"fields":.object(["Status":stored ?? old])])
                data = path == records ? F.page([row]) : .object(["record":row])
            } else {
                data = try F.get(path,query)
            }
        case .replace(let body):
            #expect(path == records + ["recA"])
            let expected: CJ = kind == 3 ? .string(label) : .array([.string("Review"),.string(label)])
            #expect(body == .object(["fields":.object(["Status":expected])]))
            stored = body["fields"]?["Status"]
            updates += 1
            data = .object(["record":.object(["record_id":.string("recA")])])
        default: throw ComponentAdapterError.failed
        }
        let raw = try JSONEncoder().encode(CJ.object(["code":.int(0),"data":data]))
        return try LarkRegion.decode(.init(status:200,headers:["content-type":"application/json"],body:raw))
    }
}

struct GroupS06bOptionTests {
    @Test func noAdditionalChoiceFromLineBreaks() async {
        for region in [LarkRegion.feishu,.lark] {
            for separator in ["\n","\r","\r\n","\u{B}","\u{C}","\u{85}","\u{2028}","\u{2029}","\u{1E}"] {
                let forged = "Pending" + separator + "optX=Completed"
                let table = LarkOptionTable(region,3,label:forged)
                await #expect(throws:ComponentAdapterError.invalid) { try await table.perform("fields") }
                let key = LarkOptionTable(region,4,key:"optB" + separator + "optX")
                await #expect(throws:ComponentAdapterError.invalid) { try await key.perform("fields") }
            }
        }
    }

    @Test func selectByIDAndReadBackExactLabel() async throws {
        for region in [LarkRegion.feishu,.lark] {
            for kind in [3,4] {
                let table = LarkOptionTable(region,kind)
                let fields = try await table.perform("fields")
                let options = try #require(fields["items"]?.list.first?["options"]?.stringValue)
                #expect(options == "optA=Review\noptB=已完成=Done")
                let records = try await table.perform("records")
                let row = try #require(records["items"]?.list.first)
                let version = try #require(row["version"]?.stringValue)
                let schema = try #require(fields["schema"]?.stringValue)
                #expect(records["schema"] == fields["schema"])
                let change = ["schema":schema,"fieldName":"Status","record":"recA","version":version,
                              "before":"Review","value":kind == 3 ? "optB" : "optA,optB"]
                let renamed = LarkOptionTable(region,kind,label:"Review\noptB=Completed")
                await #expect(throws:ComponentAdapterError.invalid) { try await renamed.perform("update",change) }
                #expect(await renamed.updates == 0)
                let result = try await table.perform("update",change)
                #expect(result["verified"] == .bool(true))
                let display = kind == 3 ? "已完成=Done" : "Review · 已完成=Done"
                #expect(result["items"]?.list.first?["value"] == .string(display))
                #expect(await table.updates == 1)
            }
        }
    }
}
