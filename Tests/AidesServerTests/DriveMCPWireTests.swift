#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DriveMCPWireTests {
    func configuration(_ ask: @escaping @Sendable (GmailMCPForm) async throws -> String?) throws -> GmailMCPConfiguration {
        var pins = [String:String]()
        for name in ["search_files","get_file_metadata","read_file_content"] {
            let tool: CJ = .object(["name":.string(name), "inputSchema":.object(["type":.string("object")])])
            pins[name] = try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(tool))
        }
        return .init(pins:pins,reviewedAt:.now,ask:ask)
    }

    func client(_ peer: GmailMCPTests.Peer, operation: String = "find",
                ask: @escaping @Sendable (GmailMCPForm) async throws -> String? = { _ in "ALLOW_ONCE" })
        async throws -> WorkspaceMCPClient {
        let template = peer.session(operation)
        let route = DriveMCPCommandTests().route(operation)
        let session = ServiceSession(template.request,route:route,transport:peer.transport,account:nil,endpoint:nil)
        return try await WorkspaceMCPClient.driveFixture(session,configuration:configuration(ask))
    }

    @Test func isolatedEndpointsAndReviewedTools() async throws {
        try await GmailMCPTests().loopback { peer in
            let target = try ServiceEndpoint(official:"https://drivemcp.googleapis.com/mcp/v1")
            let headers = ["Mcp-Method":"tools/call","Mcp-Name":"search_files","MCP-Protocol-Version":"2026-07-28"]
            for method in ["GET","POST"] {
                await #expect(throws:ServiceTransportError.request) {
                    try await peer.transport.send(target,url:target.url(),method:method,headers:headers)
                }
            }
            await #expect(throws:ComponentAdapterError.denied) {
                try await WorkspaceMCPClient.drive(peer.session("find"), configuration:configuration { _ in nil })
            }
            #expect(peer.hits.isEmpty)
            let drive = try await client(peer)
            await #expect(throws:ComponentAdapterError.denied) { try await drive.call(.labels) }
            let gmail = try await WorkspaceMCPClient.fixture(peer.session("find"),configuration:peer.config(for:.labels))
            await #expect(throws:ComponentAdapterError.denied) { try await gmail.callDrive(.search("Agenda",token:nil)) }
            for mode in ["drift","old","duplicate","cursor","url","injection","other","replaceArgument","replaceState",
                         "replaceTool","blocked","credential","multiple","peerRPC","textOnly","redirect"] {
                try peer.scenario(mode)
                await #expect(throws:(any Error).self) {
                    try await client(peer) { _ in Issue.record("Unsafe form reached user"); return nil }
                        .callDrive(.search("Agenda",token:nil))
                }
            }
            #expect(!peer.hits.contains("tools/call resume"))
        }
    }

    @Test func unrelatedToolDriftBlocksBothDisclosureAndApprovalResume() async throws {
        try await GmailMCPTests().loopback { peer in
            // Only the read_file_content descriptor has changed. Even a
            // metadata-only search must fail before sending its keyword.
            try peer.scenario("changedTool")
            await #expect(throws:ComponentAdapterError.conflict) {
                try await client(peer).callDrive(.search("Agenda",token:nil))
            }
            #expect(peer.calls == 0)
            try peer.scenario("normal")
            await #expect(throws:ComponentAdapterError.conflict) {
                try await client(peer) { _ in
                    try peer.scenario("changedTool")
                    return "ALLOW_ONCE"
                }.callDrive(.search("Agenda",token:nil))
            }
            #expect(peer.calls == 1)
            #expect(!peer.hits.contains("tools/call resume"))
        }
    }

    @Test func refusalReplayAndRevocation() async throws {
        try await GmailMCPTests().loopback { peer in
            let refused = peer.root.appending(path:"refused")
            for mode in ["refuse", "dismiss"] {
                try peer.scenario(mode)
                await #expect(throws:ComponentAdapterError.denied) {
                    try await client(peer) { _ in mode == "refuse" ? "DENY_ONCE" : nil }
                        .callDrive(.search("Agenda",token:nil))
                }
                #expect(FileManager.default.fileExists(atPath:refused.path))
                try FileManager.default.removeItem(at:refused)
            }
            try peer.scenario("again")
            await #expect(throws:ComponentAdapterError.conflict) {
                try await client(peer).callDrive(.search("Agenda",token:nil))
            }
            try peer.scenario("rate")
            await #expect(throws:GmailMCPError.rateLimited(17)) {
                try await client(peer).callDrive(.search("Agenda",token:nil))
            }
            try peer.scenario("normal")
            let before = peer.calls
            await #expect(throws:ComponentAdapterError.denied) {
                try await client(peer) { _ in
                    try Data().write(to:peer.root.appending(path:"revoked"))
                    return "ALLOW_ONCE"
                }.callDrive(.search("Agenda",token:nil))
            }
            #expect(peer.calls == before + 1)
        }
    }

    @Test func versionPinnedRead() async throws {
        try await GmailMCPTests().loopback { peer in
            try peer.scenario("sse")
            var refs = DriveAgentReferences()
            let find = try await client(peer) { form in
                #expect(form.tool == "search_files" && form.message == "**Preview**\nOriginal")
                #expect(form.choices.map(\.id) == ["DENY_ONCE","ALLOW_ONCE","ALLOW_TOOL_ALWAYS"])
                return "ALLOW_ONCE"
            }
            let page = try await refs.run("find",input:DriveMCPCommandTests().find,call:find.callDrive)
            let row = try #require(page["items"]?.list.first)
            let input = try CJ.object(["id":#require(row["id"]), "version":#require(row["version"])])
            #expect(row["title"] == .string("Agenda") && row["owner"] == nil && row["viewUrl"] == nil)
            let details = try await client(peer,operation:"details")
            let result = try await refs.run("details",input:input,call:details.callDrive)
            #expect(result["items"]?.list.first == row)
            try peer.scenario("changed")
            let extract = try await client(peer,operation:"extract")
            await #expect(throws:ComponentAdapterError.conflict) {
                try await refs.run("extract",input:input,call:extract.callDrive)
            }
            try peer.scenario("saved")
            let output = try await refs.run("extract",input:input,call:extract.callDrive)
            #expect(output["items"]?.list.first?["text"] == .string("Fixture excerpt"))
            #expect(peer.calls == 13)
        }
    }
}
#endif
