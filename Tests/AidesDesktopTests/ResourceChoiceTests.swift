import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ResourceChoiceTests {
    let host = UUID(), client = UUID(), ticket = UUID(), project = UUID(), area = UUID()
    var binding: ComponentJSON {
        .object(["area":.string(area.uuidString), "entry":.string("workbook"), "projects":.array([.string(project.uuidString)]),
                 "installation":.string(UUID().uuidString), "connection":.string(UUID().uuidString),
                 "id":.string(UUID().uuidString), "version":.number(3), "resources":.array([.string("book")]),
                 "untrusted":.string("/tmp/not-sent")])
    }
    func row(_ scope: ResourceScope) -> ComponentJSON {
        scope.fields.updating("requester",.string(client.uuidString)).updating("id",.string(ticket.uuidString))
            .updating("name",.string("Selected")).updating("status",.string("ready"))
    }

    @Test func onlyAcceptTheRequestedResource() throws {
        let source = ResourceScope(target:host,binding:binding,purpose:"source",folder:false,actions:["metric"],
                                   metric:ComponentCellMetric(sheet:"Data",cell:"A3"))
        let request = source.request("available")
        #expect(request["untrusted"] == nil && request["path"] == nil && request["version"] == .number(3))
        #expect(request["resource"] == .string("book") && !source.folder && request["binding"] != nil)
        let reply = row(source).updating("name",nil)
        let result = try ReadyResource(reply,scope:source,requester:client,expected:ticket)
        #expect(result.id == ticket && result.requester == client)
        for key in ["id","target","requester","purpose","area","entry","installation","connection","binding",
                    "version","folder","actions","projects","resource","sheet","cell","status","path","name"] {
            let wrong = reply.updating(key,.string("/tmp/replaced"))
            #expect(throws:(any Error).self) { try ReadyResource(wrong,scope:source,requester:client,expected:ticket) }
        }
        #expect(throws:(any Error).self) { try ReadyResource(reply,scope:source,requester:UUID()) }
        #expect(throws:(any Error).self) { try ReadyResource(reply,scope:source,requester:client,expected:UUID()) }
    }

    @Test func projectScopeAndHostOnlyStaging() throws {
        let scope = ResourceScope(target:host,project:project,area:area,previous:UUID(),platform:.trustedMac,canReport:true)
        let reply = row(scope)
        for key in ["previous","project","platform","canReport"] {
            #expect(throws:(any Error).self) { try ReadyResource(reply.updating(key,nil),scope:scope,requester:client) }
        }
        #expect(ResourcePrompt(reply,host:host) == nil)
        let waiting = reply.updating("status",.string("pending"))
        #expect(ResourcePrompt(waiting,host:client) == nil)
        let prompt = try #require(ResourcePrompt(waiting,host:host))
        #expect(prompt.folder && !prompt.metric)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let token = UUID()
        let file = try prompt.stage(root,ticket:token,root:root)
        #expect(file.lastPathComponent == token.uuidString + ".directory")
        let staged = try JSONDecoder().decode([String:String].self,from:Data(contentsOf:file))
        #expect(staged == ["request": ticket.uuidString,"path":root.path])
        #expect(throws:(any Error).self) { try prompt.stage(root,ticket:token,root:root) }
        #expect(scope.request("start",reuse:token)["reuse"] == .string(token.uuidString))
    }
}
