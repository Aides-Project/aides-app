import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS06bVisibilityTests {
    typealias F = LarkInternational

    // Probe the view detail, not the less detailed result of listing views.
    private func run(_ region: LarkRegion, hidden: CJ?, operation: String = "fields",
                     caller: String = "view", stopAfterDetail: Bool = false) async throws -> CJ {
        let resource = region.rawValue + ".company.folderA"
        var input = F.values
        input["resource"] = resource
        if operation == "fields" { input["field"] = nil }
        if operation == "create" || operation == "update" {
            input["schema"] = String(repeating:"1",count:64)
            input["fieldName"] = "Task"
            input["value"] = "Pending"
            if operation == "update" {
                input["record"] = "recA"
                input["before"] = "Draft"
                input["version"] = String(repeating:"2",count:64)
            }
        }
        let api = try LarkAPI(region:region,operation:operation,input:.object(input.mapValues(CJ.string)),
                              selector:resource,settings:.object(["resources":.array([.string(resource)])]),
                              subject:"company:ou_self",binding:"install",caller:caller) { command,path,query in
            guard case .get = command else {
                Issue.record("Unexpected mutation")
                throw ComponentAdapterError.failed
            }
            if path == ["drive","v1","files"] {
                var file = try #require(F.file.objectValue)
                file["url"] = .string("https://team." + region.domain + "/base/baseA")
                return .object(["files":.array([.object(file)]),"has_more":.bool(false)])
            }
            if path == F.table + ["views","vewA"] {
                var properties: [String:CJ] = ["filter_info":.null]
                properties["hidden_fields"] = hidden
                let view = CJ.object(["view_id":.string("vewA"),"view_name":.string("Open"),
                                      "view_type":.string("grid"),"property":.object(properties)])
                let body = try JSONEncoder().encode(CJ.object(["code":.int(0),"data":.object(["view":view])]))
                return try LarkRegion.decode(.init(status:200,headers:["content-type":"application/json"],body:body))
            }
            if stopAfterDetail && path.starts(with:F.table) {
                Issue.record("Visibility unknown, queried \(path.last ?? "unknown")")
                throw ComponentAdapterError.failed
            }
            return try F.get(path,query)
        }
        return try await api.perform(tables:LarkTables.run)
    }

    @Test func omittedVisibilityDeniesBeforeFieldAndRecordRequests() async {
        for region in [LarkRegion.lark,.feishu] {
            for (operation,caller) in [("fields","view"),("records","view"),("records","widget"),
                                       ("create","view"),("update","view")] {
                await #expect(throws:ComponentAdapterError.denied) {
                    try await run(region,hidden:nil,operation:operation,caller:caller,stopAfterDetail:true)
                }
            }
        }
    }

    @Test func malformedVisibilityDoesNotImplyAllVisible() async {
        for value in [CJ.bool(false),.string(""),.array([.null]),.array([.string("fldB"),.string("fldB")]),
                      .array([.string("a/b")])] {
            await #expect(throws:ComponentAdapterError.denied) {
                try await run(.lark,hidden:value,stopAfterDetail:true)
            }
        }
    }

    @Test func explicitEmptyAndHiddenIDsRemainDistinct() async throws {
        for region in [LarkRegion.lark,.feishu] {
            for empty in [CJ.null,.array([])] {
                let fields = try await run(region,hidden:empty)
                #expect(fields["items"]?.list.compactMap { $0["id"]?.stringValue } == ["fldA","fldB","fldC"])
            }
            let hidden = CJ.array([.string("fldA")])
            let filtered = try await run(region,hidden:hidden)
            #expect(filtered["items"]?.list.compactMap { $0["id"]?.stringValue } == ["fldB","fldC"])
            await #expect(throws:ComponentAdapterError.denied) {
                try await run(region,hidden:hidden,operation:"records")
            }
        }
    }
}
