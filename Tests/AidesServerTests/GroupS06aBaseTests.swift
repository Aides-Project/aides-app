import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor FeishuBaseReplay {
    var records: [String:String] = ["rec1":"Draft"]
    var field = "Action"
    var writes = 0
    var loseNextReceipt = false
    func rename() { field = "Renamed" }
    func interrupt() { loseNextReceipt = true }

    func reply(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> CJ {
        let tables = ["bitable","v1","apps","base","tables"]
        let root = tables + ["tbl1"]
        func list(_ rows: [CJ]) -> CJ { .object(["items":.array(rows),"has_more":.bool(false)]) }
        func record(_ id: String, _ content: String) -> CJ {
            .object(["record_id":.string(id),"fields":.object([field:.string(content),"other":.string("private")])])
        }
        switch command {
        case .get:
            if path == ["authen","v1","user_info"] {
                return .object(["open_id":.string("ou_123"),"tenant_key":.string("tenant")])
            }
            if path == ["drive","v1","files"] {
                return FeishuFixture.files([FeishuFixture.file("base",type:"bitable")])
            }
            if path == tables { return list([.object(["table_id":.string("tbl1"),"name":.string("Agenda")])]) }
            let view = CJ.object(["view_id":.string("vew1"),"view_name":.string("Weekly"),
                                 "view_type":.string("grid"),"property":.object(["hidden_fields":.array([])])])
            if path == root + ["views"] { return list([view]) }
            if path == root + ["views","vew1"] { return .object(["view":view]) }
            if path == root + ["fields"] {
                return list([.object(["field_id":.string("fld1"),"field_name":.string(field),"type":.int(1)])])
            }
            if path == root + ["records"] {
                #expect(query.contains(.init(name:"view_id",value:"vew1")))
                return list(records.keys.sorted().map { record($0,records[$0] ?? "") })
            }
            if let id = path.last, path == root + ["records",id], let value = records[id] {
                return .object(["record":record(id,value)])
            }
            throw ComponentAdapterError.invalid
        case .replace(let body), .post(let body):
            guard let fields = body["fields"]?.objectValue, fields.count == 1,
                  let content = fields[field]?.stringValue else { throw ComponentAdapterError.denied }
            let id: String
            if case .post = command {
                #expect(path == root + ["records"])
                #expect(query.contains { $0.name == "client_token" && UUID(uuidString:$0.value ?? "") != nil })
                id = "rec" + String(records.count + 1)
            } else {
                #expect(path == root + ["records","rec1"])
                id = "rec1"
            }
            records[id] = content
            writes += 1
            if loseNextReceipt { loseNextReceipt = false; throw ComponentAdapterError.unknown }
            return .object(["record":record(id,content)])
        default: throw ComponentAdapterError.denied
        }
    }
}

struct GroupS06aBaseTests {
    private let base = ["file":"base","table":"tbl1","view":"vew1"]
    private func api(_ replay: FeishuBaseReplay, _ op: String, _ fields: [String:String],
                     caller: String = "view") throws -> LarkAPI {
        try FeishuFixture.api(op,fields,caller:caller) { try await replay.reply($0,$1,$2) }
    }

    @Test func allRoutesBoundToMainlandUser() throws {
        #expect(GroupS06a.routes.count == 9)
        for route in GroupS06a.routes {
            #expect(route.origin == "https://open.feishu.cn" && route.profile == "feishu")
            #expect(route.methods == ["oauth"] && route.uses == [.display] && route.scopes.contains("folder.read"))
            #expect(route.callers == (route.operation == "records" ? ["view","widget"] : ["view"]))
            #expect(route.requiresResource && route.inputs.contains("resource"))
        }
    }

    @Test func twoRowsSeparateApprovalsAndReconciliation() async throws {
        let replay = FeishuBaseReplay(), gate = LarkGate()
        let tables = try await api(replay,"tables",["file":"base"]).read(tables:LarkTables.run)
        #expect(tables["items"]?.arrayValue?.first?["title"] == .string("Agenda"))
        let views = try await api(replay,"views",["file":"base","table":"tbl1"]).read(tables:LarkTables.run)
        #expect(views["items"]?.arrayValue?.first?["id"] == .string("vew1"))
        let fields = try await api(replay,"fields",base).read(tables:LarkTables.run)
        let schema = try #require(fields["schema"]?.stringValue)
        var draft = base
        draft["schema"] = schema
        draft["field"] = "fld1"
        draft["fieldName"] = "Action"
        draft["value"] = "First"
        let first = try await gate.write(api(replay,"create",draft),tables:LarkTables.run)
        #expect(first["verified"] == .bool(true) && first["id"] == .string("rec2"))
        draft["value"] = "Second"
        await replay.interrupt()
        let second = try api(replay,"create",draft)
        await #expect(throws: ComponentAdapterError.unknown) { try await gate.write(second,tables:LarkTables.run) }
        let view = try await api(replay,"records",base.merging(["query":"second"]) { $1 }).read(tables:LarkTables.run)
        #expect(view["items"]?.arrayValue?.count == 1 && view["items"]?.arrayValue?.first?["id"] == .string("rec3"))
        #expect(await replay.writes == 2)
    }

    @Test func narrowWritesAndRejectRenamedColumn() async throws {
        let replay = FeishuBaseReplay(), gate = LarkGate()
        let widget = try await api(replay,"records",base,caller:"widget").read(tables:LarkTables.run)
        #expect(widget["schema"] == nil && widget["items"]?.arrayValue?.first?["version"] == nil)
        let rows = try await api(replay,"records",base).read(tables:LarkTables.run)
        let row = try #require(rows["items"]?.arrayValue?.first)
        var draft = base
        draft["field"] = "fld1"
        draft["fieldName"] = "Action"
        draft["value"] = "Reviewed"
        draft["schema"] = rows["schema"]?.stringValue
        draft["record"] = "rec1"
        draft["before"] = "Draft"
        draft["version"] = row["version"]?.stringValue
        let update = try api(replay,"update",draft)
        let received = try await gate.write(update,tables:LarkTables.run)
        #expect(received["verified"] == .bool(true) && received["id"] == .string("rec1"))
        await #expect(throws: ComponentAdapterError.conflict) { try await gate.write(update,tables:LarkTables.run) }
        await replay.rename()
        await #expect(throws: ComponentAdapterError.conflict) { try await gate.write(update,tables:LarkTables.run) }
        #expect(await replay.writes == 1)
    }
}
