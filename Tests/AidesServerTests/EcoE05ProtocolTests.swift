import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE05ProtocolTests {
    @Test func accessAndTools() throws {
        let routes = EcoE05.routes
        #expect(routes.count == 13)
        for route in routes {
            #expect(route.requiresResource == (route.operation != "create"))
            #expect(route.methods == ["oauth"])
            #expect(route.scopes == ["file"])
            #expect(route.uses.contains(.storage) == (route.operation == "export"))
            #expect(route.uses.isDisjoint(with:[.index,.cloudModel,.vector,.automation]))
            if route.profile == "googlesheetsagent" {
                #expect(route.callers == ["agent"])
                #expect(route.uses == [.localModel,.display])
                #expect(!["open","create","export"].contains(route.operation))
                _ = try WorkspaceMCPProduct.sheets.authorize(tool:"get_spreadsheet",on:route)
                if route.action == "update" {
                    _ = try WorkspaceMCPProduct.sheets.authorize(tool:"update_spreadsheet",on:route)
                }
            } else {
                #expect(route.profile == "googlesheets")
                #expect(route.callers == ["view"])
                #expect(!route.uses.contains(.localModel))
            }
        }
        #expect(throws: ComponentAdapterError.denied) { try SheetsCommand.create("Draft").agentRequest() }
    }

    @Test func protocolFailures() throws {
        let headers = ["content-type":"application/json"]
        for (status,error) in [(401,ComponentAdapterError.denied),(403,.denied),(429,.unavailable),(503,.unavailable),
                               (500,.failed),(409,.conflict),(202,.invalid)] {
            #expect(throws:error) { try SheetsCommand.decode(.init(status:status,headers:headers,body:Data())) }
        }
        let body = Data(#"{"spreadsheetId":"F"}"#.utf8)
        let root = try SheetsCommand.decode(.init(status:200,headers:headers,body:body))
        #expect(root["spreadsheetId"] == .string("F"))
        #expect(throws:(any Error).self) {
            try SheetsCommand.decode(.init(status:200,headers:headers,body:Data("{".utf8)))
        }
    }

    actor Recorder {
        private(set) var writes = 0
        let disconnect: Bool
        init(disconnect: Bool = false) { self.disconnect = disconnect }
        func send(_ command: SheetsCommand) throws -> CJ {
            let (tool,args) = try command.agentRequest()
            #expect(args["spreadsheetId"] == .string("F"))
            switch command {
            case .get:
                #expect(tool == "get_spreadsheet")
                #expect(args["ranges"] == .array([.string("'2026'!B3:B5")]))
                #expect(command.query.last?.value == "'2026'!B3:B5")
                #expect(command.query.first?.value?.contains("notes") == false)
                let last = CJ.object(["userEnteredValue":.object(["formulaValue":.string("=SUM(B3:B4)")]),
                                      "effectiveValue":.object(["numberValue":.number(46024.25)])])
                return EcoE05GridTests.root(last:writes > 0 ? last : nil)
            case .update:
                #expect(tool == "update_spreadsheet")
                #expect(args["requests"]?.list.first?["updateCells"]?["range"]?["startRowIndex"] == .int(4))
                writes += 1
                if disconnect { throw ComponentAdapterError.unknown }
                return .object(["spreadsheetId":.string("F"),"replies":.array([.object([:])])])
            case .create: throw ComponentAdapterError.denied
            }
        }
    }

    @Test func previewCommitAndReadback() async throws {
        let recorder = Recorder()
        func run(_ op: String, _ version: CJ? = nil, _ revision: Int = 2, mock: Recorder) async throws -> CJ {
            var input: [String:CJ] = ["sheet":.string("2026"),"sheetId":.string("7"),"range":.string("B3:B5"),
                                      "mode":.string("formula"),"draft":.string("=SUM(B3:B4)")]
            input["version"] = version
            let api = SheetsAPI(file:"F",authority:.string("binding"),input:.object(input),operation:op,
                                metadata:{ _ in .int(revision) },exchange:{ try await mock.send($0) })
            return try await api.run()
        }
        let preview = try await run("preview",mock:recorder)
        let version = try #require(preview["version"])
        await #expect(throws:ComponentAdapterError.conflict) { try await run("formula",version,3,mock:recorder) }
        await #expect(throws:ComponentAdapterError.denied) { try await run("commit",version,mock:recorder) }
        #expect(await recorder.writes == 0)
        let fresh = try await run("preview",mock:recorder)
        let verified = try await run("formula",fresh["version"],mock:recorder)
        #expect(verified["verified"] == .bool(true))
        #expect(verified["cells"]?.list.last?["formula"] == .string("=SUM(B3:B4)"))
        #expect(verified["cells"]?.list.last?["calculated"] == .string("46024.25"))
        await #expect(throws:ComponentAdapterError.conflict) { try await run("formula",version,mock:recorder) }
        #expect(await recorder.writes == 1)
        let lost = Recorder(disconnect:true)
        let pending = try await run("preview",mock:lost)
        await #expect(throws:ComponentAdapterError.unknown) { try await run("formula",pending["version"],mock:lost) }
        #expect(await lost.writes == 1)
    }

    @Test func expiryAndReplay() async throws {
        let reviews = SheetsReviews(), now = Date.now
        let ticket = try await reviews.issue("a",now:now)
        try await reviews.consume(ticket,fingerprint:"a",now:now)
        await #expect(throws:ComponentAdapterError.conflict) { try await reviews.consume(ticket,fingerprint:"a") }
        let stale = try await reviews.issue("a",now:now)
        await #expect(throws:ComponentAdapterError.conflict) {
            try await reviews.consume(stale,fingerprint:"a",now:now.addingTimeInterval(300))
        }
        let draft = CJ.object(["sheet":.string("May"),"sheetId":.string("7"),"range":.string("B3:B5"),
                               "mode":.string("formula"),"draft":.string("=SUM(B3:B4)"),"version":.string(ticket)])
        let prompt = try EcoE05.summary(draft,account:"Office",operation:"formula",file:"Picked")
        #expect(prompt.contains("=SUM(B3:B4)") && prompt.contains("B3:B5") && !prompt.contains(ticket))
        #expect(throws:ComponentAdapterError.denied) {
            try EcoE05.summary(draft,account:"Office",operation:"commit",file:"Picked")
        }
    }

    @Test func createAndCheck() async throws {
        let root = EcoE05GridTests.root()
        let created = try await SheetsAPI.create(title:"Ledger") { command in
            switch command {
            case .create("Ledger"),.get("F",nil): return root
            default: throw ComponentAdapterError.invalid
            }
        }
        #expect(created["id"] == .string("F"))
        await #expect(throws: ComponentAdapterError.unknown) {
            try await SheetsAPI.create(title:"Another") { _ in root }
        }
    }
}
