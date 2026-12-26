import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor LarkBaseReplay {
    typealias F = LarkInternational
    enum Scenario { case normal, renamed, removed, mismatch, lost, blocked }
    let scenario: Scenario
    var row = "Draft"
    private(set) var submissions = 0
    private(set) var reads = 0
    private(set) var creation: String?
    private(set) var client: String?

    init(_ scenario: Scenario = .normal) { self.scenario = scenario }

    func respond(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> CJ {
        let records = F.table + ["records"]
        let id: String
        switch command {
        case .get:
            if scenario == .blocked { throw ComponentAdapterError.denied }
            if path == records {
                let rows = scenario == .removed ? [] : [F.record("recA",value:row)]
                return F.page(rows + (creation.map { [F.record("recNew",value:$0)] } ?? []))
            }
            if path == records + ["recA"] || path == records + ["recNew"] {
                reads += 1
                let value = scenario == .mismatch ? "Not confirmed" : creation ?? row
                return .object(["record":F.record(path.last ?? "",value:value)])
            }
            return try F.get(path,query,name:scenario == .renamed ? "Renamed" : "Task")
        case .post(let data):
            #expect(path == records)
            #expect(data == .object(["fields":.object(["Task":.string("Publish")])]))
            #expect(query.contains(.init(name:"user_id_type",value:"open_id")))
            client = query.first { $0.name == "client_token" }?.value
            creation = "Publish"
            id = "recNew"
        case .replace(let data):
            #expect(path == records + ["recA"])
            #expect(data == .object(["fields":.object(["Task":.string("Publish")])]))
            #expect(query == [.init(name:"user_id_type",value:"open_id")])
            row = "Publish"
            id = "recA"
        default: throw ComponentAdapterError.denied
        }
        submissions += 1
        if scenario == .lost { throw ComponentAdapterError.unknown }
        return .object(["record":.object(["record_id":.string(id)])])
    }
}

struct GroupS06bWriteTests {
    typealias F = LarkInternational

    private func edit(_ server: LarkBaseReplay, create: Bool = false, binding: String = "installed-bound-A",
                      change: [String:String] = [:], requestID: UUID = UUID()) async throws -> CJ {
        let preview = try await F.read().list()
        var input = F.values
        input["fieldName"] = "Task"
        input["schema"] = preview["schema"]?.stringValue
        input["value"] = "Publish"
        if !create {
            input["record"] = "recA"
            input["version"] = preview["items"]?.list.first?["version"]?.stringValue
            input["before"] = "Draft"
        }
        input.merge(change) { _,value in value }
        let api = try F.api(create ? "create":"update",input,binding:binding,requestID:requestID) { try await server.respond($0,$1,$2) }
        return try await LarkGate().write(api,tables:LarkTables.run)
    }

    @Test func operationBindings() throws {
        let routes = GroupS06b.routes
        #expect(routes.count == 9)
        for route in routes {
            #expect(route.profile == "lark" && route.origin == "https://open.larksuite.com")
            #expect(route.methods == ["oauth"] && route.uses == [.display])
            #expect(route.callers == (route.operation == "records" ? ["widget","view"] : ["view"]))
        }
        let put = try #require(routes.first(where:{ $0.operation == "update" }))
        #expect(put.scopes == ["folder.read","base.read","base.update"])
        let path = ["open-apis"] + F.table + ["records","recA"]
        let command = ServiceCommand.replace(.object(["fields":.object(["Task":.string("Publish")])]))
        let wire = try command.prepare(on:ServiceEndpoint(official:put.origin),path:path,
                                       action:put.action,headers:[:],profile:put.profile)
        #expect(wire.mutating && wire.method == "PUT")
        for (profile,action) in [("lark","read"),("feishu","update")] {
            #expect(throws: (any Error).self) {
                try command.prepare(on:ServiceEndpoint(official:put.origin),path:path,action:action,
                                    headers:[:],profile:profile)
            }
        }
    }

    @Test func approvedSingleCellAndReadback() async throws {
        let server = LarkBaseReplay()
        let result = try await edit(server)
        #expect(result["verified"] == .bool(true))
        #expect(result["items"]?.list.first?["id"] == .string("recA"))
        #expect(result["items"]?.list.first?["before"] == .string("Draft"))
        #expect(result["items"]?.list.first?["value"] == .string("Publish"))
        #expect(await server.reads == 1)
        await #expect(throws:(any Error).self) { try await edit(server) }
        #expect(await server.submissions == 1)
        let creation = LarkBaseReplay()
        let request = UUID()
        #expect(try await edit(creation,create:true,requestID:request)["verified"] == .bool(true))
        #expect(await creation.submissions == 1)
        #expect(await creation.client == request.uuidString.lowercased())
        #expect(await creation.reads == 1)
    }

    @Test func staleApprovalAndRevokedAccountDoNotWrite() async throws {
        for scenario in [LarkBaseReplay.Scenario.renamed,.removed,.blocked] {
            let server = LarkBaseReplay(scenario)
            await #expect(throws:(any Error).self) { try await edit(server) }
            #expect(await server.submissions == 0)
        }
        let server = LarkBaseReplay()
        for patch in [["fieldName":"Renamed"],["field":"fldB"],["field":"fldC","fieldName":"Formula"],
                      ["version":"old"],["before":"changed"],["schema":"wrong"],["value":""],["record":"recGone"]] {
            await #expect(throws:(any Error).self) { try await edit(server,change:patch) }
        }
        await #expect(throws:(any Error).self) { try await edit(server,binding:"reauthorized") }
        #expect(await server.submissions == 0)
    }

    @Test func lostReplyReconcilesWithoutAutomaticRetry() async throws {
        let server = LarkBaseReplay(.lost)
        await #expect(throws:(any Error).self) { try await edit(server,create:true) }
        let paired = try F.api("records",F.values) { try await server.respond($0,$1,$2) }
        let rows = try await paired.read(tables:LarkTables.run)
        #expect(rows["items"]?.list.filter { $0["id"] == .string("recNew") }.count == 1)
        #expect(await server.submissions == 1)
        let changed = LarkBaseReplay(.mismatch)
        await #expect(throws:(any Error).self) { try await edit(changed) }
        #expect(await changed.reads == 1)
        #expect(await changed.submissions == 1)
    }
}
