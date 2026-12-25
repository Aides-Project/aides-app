#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GmailMCPTests {
    struct Peer: Sendable {
        let root: URL
        let transport: ServiceTransport
        let host: AidesServer.Host
        let store: StateStore<ServerState>

        func scenario(_ value: String) throws {
            try Data(value.utf8).write(to:root.appending(path:"scenario"))
        }
        var hits: [String] {
            (try? String(contentsOf:root.appending(path:"hits"),encoding:.utf8).split(separator:"\n").map(String.init)) ?? []
        }
        var calls: Int { hits.filter { $0.hasPrefix("tools/call") }.count }

        func session(_ operation: String, change: String = "archive", action: String? = nil) -> ServiceSession {
            let route = ServiceRoute(profile:"gmailagent",operation:operation,
                action:action ?? (["change","trash"].contains(operation) ? "update" : "read"),
                origin:"https://gmailmcp.googleapis.com",endpoint:.specialized,methods:["oauth"],
                scopes:["mail.agent","mail.list","mail.body","mail.organize","mail.trash","mail.draft","mail.send","mail.forward","mail.attachment"],
                callers:["agent"],inputs:[],requiresResource:false)
            let binding = ComponentBinding(area:UUID(),component:"test",kind:.connector,entry:"gmailagent")
            let request = HostRequest(input:.object(["change":.string(change)]),operation:.null,execution:.null,settings:.null,
                action:route.action,capability:"service",caller:"agent",profile:route.profile,binding:binding,
                device:UUID(),id:UUID(),target:nil,directory:nil,host:host,store:store,selector:nil,
                localModel:nil,conditional:nil,check:{
                    if FileManager.default.fileExists(atPath:root.appending(path:"revoked").path) {
                        throw ComponentAdapterError.denied
                    }
                },credential:{ nil })
            return ServiceSession(request,route:route,transport:transport,account:nil,endpoint:nil)
        }

        func config(for command: GmailMCPCommand, at date: Date = .now,
                    ask: @escaping @Sendable (GmailMCPForm) async throws -> String? = { _ in "ALLOW_ONCE" })
            throws -> GmailMCPConfiguration {
            let descriptor: CJ = .object(["name":.string(command.name),"inputSchema":.object(["type":.string("object")])])
            let pin = try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(descriptor))
            return .init(pins:[command.name:pin],reviewedAt:date,ask:ask)
        }
        func call(_ session: ServiceSession, _ cmd: GmailMCPCommand,
                  ask: @escaping @Sendable (GmailMCPForm) async throws -> String? = { _ in "ALLOW_ONCE" }) async throws -> CJ {
            let client = try await WorkspaceMCPClient.fixture(session,configuration:config(for:cmd,ask:ask))
            return try await client.call(cmd)
        }
    }

    func loopback(_ body: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/gmail_mcp.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"fixture").path])
        let peer = Peer(root:root,transport:.init(loopbackTestAnchor:anchor,port:port),host:host,
                        store:try await AidesService(host:host).store)
        try peer.scenario("normal")
        try await body(peer)
    }

    @Test func approvalsAndStreaming() async throws {
        try await loopback { peer in
            let find = peer.session("find")
            let data = try await peer.call(find,.search(query:"subject:Hello",limit:5)) { form in
                #expect(form.operationID == find.request.id && form.tool == "search_threads")
                #expect(form.message == "**Preview**\nOriginal" && form.question == "Allow this action?")
                #expect(form.choices.map(\.label) == ["拒绝","仅本次允许","始终允许此工具"])
                #expect(throws:ComponentAdapterError.denied) {
                    try form.response("ALLOW_ONCE",now:form.expiresAt)
                }
                return "ALLOW_ONCE"
            }
            let message = try #require(data["threads"]?.list.first?["messages"]?.list.first)
            #expect(message["id"] == .string("m") && message["plaintextBody"] == nil && message["viewUrl"] == nil)
            #expect(peer.hits == ["server/discover","tools/list","tools/call","tools/list","tools/call resume"])
            try peer.scenario("sse")
            let result = try await peer.call(peer.session("extract"),.message(id:"m",body:true))
            #expect(result["plaintextBody"] == .string("Example"))
            let mutation = peer.session("change")
            let changed = try await peer.call(mutation,.change(id:"m",change:.archive))
            #expect(changed["messageId"] == .string("m") && mutation.possibleMutation)
            let count = peer.calls
            await #expect(throws:ComponentAdapterError.denied) {
                try await peer.call(mutation,.change(id:"m",change:.archive))
            }
            #expect(peer.calls == count)
        }
    }

    @Test func disabledAndCrossService() async throws {
        try await loopback { peer in
            let session = peer.session("find"), config = try peer.config(for:.labels)
            await #expect(throws:ComponentAdapterError.unavailable) { try await WorkspaceMCPClient.open(session) }
            await #expect(throws:ComponentAdapterError.denied) { try await WorkspaceMCPClient.open(session,configuration:config) }
            for age: TimeInterval in [-100,30 * 86400] {
                let expired = try peer.config(for:.labels,at:Date.now.addingTimeInterval(-age))
                await #expect(throws:ComponentAdapterError.unavailable) {
                    try await WorkspaceMCPClient.fixture(session,configuration:expired)
                }
            }
            for url in ["https://gmailmcp.googleapis.com/mcp/v1","https://gmail.googleapis.com/mcp/v1","https://gmailmcp.googleapis.com/mcp/v1self",
                        "https://gmailmcp.googleapis.com/mcp/v1?next=abc","https://other.test/mcp/v1"] {
                let target = try ServiceEndpoint(official: String(url.split(separator:"?")[0]))
                let headers = ["Mcp-Method":"tools/call","Mcp-Name":"get_message","MCP-Protocol-Version":"2026-07-28"]
                await #expect(throws:ServiceTransportError.request) {
                    try await peer.transport.send(target,url:target.validate(url),method:"POST",headers:headers)
                }
            }
            #expect(peer.hits.isEmpty)
        }
    }

    @Test func discoveryAndEnvelope() async throws {
        try await loopback { peer in
            for mode in ["id","old","multiple","peerRPC","repeatKey","cursor","duplicate","drift"] {
                try peer.scenario(mode)
                await #expect(throws:(any Error).self) { try await peer.call(peer.session("find"),.search(query:"subject:Hello",limit:5)) }
            }
            try peer.scenario("normal")
            let client = try await WorkspaceMCPClient.fixture(peer.session("find"), configuration:peer.config(for:.labels))
            await #expect(throws:ComponentAdapterError.unavailable) {
                try await client.call(.message(id:"m",body:false))
            }
            #expect(peer.calls == 0)
            for mode in ["textOnly","url","badEnum","other","injection","credential","redirect"] {
                try peer.scenario(mode)
                await #expect(throws:(any Error).self) {
                    try await peer.call(peer.session("find"),.search(query:"subject:Hello",limit:5)) { _ in
                        Issue.record("Unsafe request reached approval")
                        return nil
                    }
                }
            }
            #expect(peer.calls == 7)
        }
    }

    @Test func challengeCannotReplaceAuthorizedCall() async throws {
        try await loopback { peer in
            for mode in ["replaceArgument","replaceTool","replaceState"] {
                try peer.scenario(mode)
                let session = peer.session("trash")
                await #expect(throws:ComponentAdapterError.unavailable) {
                    try await peer.call(session,.trash(id:"m")) { _ in
                        Issue.record("A substituted request reached the presenter")
                        return nil
                    }
                }
                #expect(!session.possibleMutation)
            }
            #expect(peer.calls == 3 && !peer.hits.contains("tools/call resume"))
        }
    }

    @Test func stopWithoutRetry() async throws {
        try await loopback { peer in
            let cmd = GmailMCPCommand.trash(id:"m")
            for reply in [nil, "DENY_ONCE", "fake"] as [String?] {
                try peer.scenario(reply == nil ? "dismiss" : "normal")
                let session = peer.session("trash")
                await #expect(throws:ComponentAdapterError.denied) { try await peer.call(session,cmd) { _ in reply } }
                #expect(!session.possibleMutation)
            }
            #expect(peer.calls == 5 && peer.hits.filter { $0 == "tools/call resume" }.count == 2)
            let session = peer.session("trash")
            await #expect(throws:ComponentAdapterError.conflict) {
                try await peer.call(session,cmd) { _ in
                    try peer.scenario("drift")
                    return "ALLOW_ONCE"
                }
            }
            #expect(!session.possibleMutation && peer.calls == 6)
            try peer.scenario("normal")
            await #expect(throws:ComponentAdapterError.denied) {
                try await peer.call(peer.session("change"),.change(id:"m",change:.star))
            }
            #expect(peer.calls == 6)
            let revoked = peer.session("trash")
            await #expect(throws:ComponentAdapterError.denied) {
                try await peer.call(revoked,cmd) { _ in
                    try Data().write(to:peer.root.appending(path:"revoked"))
                    return "ALLOW_ONCE"
                }
            }
            #expect(!revoked.possibleMutation && peer.calls == 7)
        }
    }

    @Test func revokeWhileApprovalOpen() async throws {
        try await loopback { peer in
            let session = peer.session("trash")
            await #expect(throws:ComponentAdapterError.denied) {
                try await peer.call(session,.trash(id:"m")) { form in
                    #expect(form.choices.map(\.id) == ["DENY_ONCE", "ALLOW_ONCE"])
                    try Data().write(to:peer.root.appending(path:"revoked"))
                    try await Task.sleep(for:.seconds(5))
                    Issue.record("Revocation did not cancel the pending presenter")
                    return "ALLOW_ONCE"
                }
            }
            #expect(peer.calls == 1 && !session.possibleMutation)
        }
    }

    @Test func resultUncertainty() async throws {
        try await loopback { peer in
            let cmd = GmailMCPCommand.trash(id:"m")
            try peer.scenario("persistentTrash")
            await #expect(throws:ComponentAdapterError.unavailable) {
                try await peer.call(peer.session("trash"),cmd) { _ in
                    Issue.record("Trash may never be persistently approved")
                    return nil
                }
            }
            try peer.scenario("saved")
            await #expect(throws:ComponentAdapterError.unknown) { try await peer.call(peer.session("trash"),cmd) }
            try peer.scenario("rate")
            let limited = peer.session("trash")
            await #expect(throws:GmailMCPError.rateLimited(17)) { try await peer.call(limited,cmd) }
            #expect(!limited.possibleMutation)
            try peer.scenario("blocked")
            let blocked = peer.session("trash")
            await #expect(throws:ComponentAdapterError.denied) { try await peer.call(blocked,cmd) }
            #expect(!blocked.possibleMutation)
            try peer.scenario("again")
            await #expect(throws:ComponentAdapterError.conflict) { try await peer.call(peer.session("trash"),cmd) }
            try peer.scenario("lost")
            let lost = peer.session("trash")
            await #expect(throws:ComponentAdapterError.unknown) { try await peer.call(lost,cmd) }
            #expect(lost.possibleMutation)
            #expect(peer.calls == 8)
        }
    }

    @Test func toolSetMustRemainReviewed() async throws {
        try await loopback { peer in
            let pins = try GmailAgentOAuthTests.review().pins
            for mode in ["missingTool","changedTool"] {
                try peer.scenario(mode)
                let config = GmailMCPConfiguration(pins:pins,reviewedAt:.now,ask:{ _ in
                    Issue.record("Unreviewed tool reached approval")
                    return nil
                })
                let client = try await WorkspaceMCPClient.fixture(peer.session("find"),configuration:config)
                await #expect(throws:ComponentAdapterError.conflict) {
                    try await client.call(.search(query:"subject:Hello",limit:5))
                }
            }
            #expect(peer.calls == 0)
        }
    }

    @Test func wireMatrixDoesNotInstallAgentRoutes() async throws {
        try await loopback { peer in
            try peer.scenario("saved")
            let to = ["a@example.invalid"]
            let mail = GmailMCPMail(to:to,cc:[],bcc:[],subject:"Hello",body:"example")
            let inherited = GmailMCPMail(to:to,cc:[],bcc:[],subject:"",body:"example")
            let entries: [(String,String,GmailMCPCommand)] = [
                ("find","read",.search(query:"subject:Hello",limit:5)), ("change","update",.change(id:"m",change:.restore)),
                ("draft","create",.draft(id:"d")),
                ("draft","create",.save(id:nil,mail:mail)),
                ("send","send",.send(mail:mail)), ("reply","send",.reply(id:"m",mail:inherited)),
                ("forward","send",.forward(id:"m",mail:inherited))]
            for (operation,action,command) in entries {
                let session = peer.session(operation,change:"restore",action:action)
                _ = try await peer.call(session,command) { _ in
                    Issue.record("No Google prompt was expected")
                    return nil
                }
                #expect(session.possibleMutation == command.mutating)
            }
            #expect(peer.calls == entries.count)
        }
    }
}
#endif
