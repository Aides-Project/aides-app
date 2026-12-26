#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoGMCPWireTests {
    private func session(_ peer: GmailMCPTests.Peer, product: WorkspaceMCPProduct,
                         write: Bool = false) -> ServiceSession {
        let scopes: Set<String>
        switch product {
        case .tasks, .calendar: scopes = write ? ["read","write"] : ["read"]
        default: scopes = ["file"]
        }
        let route = ServiceRoute(profile:product.agent,operation:"fixture",action:write ? "update" : "read",
            origin:product.origin,endpoint:.specialized,methods:["oauth"],scopes:scopes,callers:["agent"],
            inputs:["resource"],uses:[.display,.localModel])
        return ServiceSession(peer.session("fixture").request,route:route,transport:peer.transport,
                              account:nil,endpoint:nil)
    }

    private func dispatch(_ session: ServiceSession, _ product: WorkspaceMCPProduct, _ tool: String,
                          key: String = "taskId", quota: GmailProjectQuota = .init(limit:5000)) async throws -> CJ {
        let descriptor: CJ = .object(["name":.string(tool),"inputSchema":.object(["type":.string("object")])])
        let pin = try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(descriptor))
        let configuration = GmailMCPConfiguration(pins:[tool:pin],reviewedAt:.now,ask:{ _ in
            Issue.record("Self-mode elicitation reached presenter")
            return nil
        },quota:quota,lease:{ try await session.check() })
        return try await WorkspaceMCPClient.workspaceFixture(session,product:product,configuration:configuration,
            tool:tool,arguments:[key:.string("selected")])
    }

    @Test func independentToolApprovalAndExpiry() throws {
        let row = EcosystemGoogleOAuth.Registration(product:.tasks,agent:true,environment:.testing,
            repositoryID:901,clientID:"85712-synthetic.apps.googleusercontent.com",reference:17,
            checks:[.publicClient,.loopbackPKCE,.identity,.refresh,.revocation,.distribution,.limitedUse,
                    .regionalAccess,.apiPermissions,.scopeMapping,.verifiedDeletion,.adminAccess,
                    .standardTier,.agentClient,.mcpAPI],
            scopes:["openid","https://www.googleapis.com/auth/tasks.readonly"])
        let provider = try #require(EcosystemGoogleOAuth.profiles([row],environment:.testing).first)
        let now = Date.now
        let id = try #require(provider.ecosystem?.reviewID)
        func review(_ tool: String, _ client: String, _ reference: String) -> WorkspaceMCPReview {
            WorkspaceMCPReview(product:.tasks,clientID:client,reviewID:reference,firstObtained:now,
                pins:[tool:String(repeating:"a",count:64)],daily:5000,perMinute:30)
        }
        let valid = review("get_task",row.clientID,id)
        try valid.validate(provider,tool:"get_task",now:now)
        for age in [-1.0, 30 * 86400.0] {
            #expect(throws:ComponentAdapterError.unavailable) {
                try valid.validate(provider,tool:"get_task",now:now.addingTimeInterval(age))
            }
        }
        for tool in ["delete_task","complete_task","read_doc"] {
            #expect(throws:ComponentAdapterError.unavailable) {
                try review(tool,row.clientID,id).validate(provider,tool:tool)
            }
        }
        for invalid in [review("get_task","other",id),review("get_task",row.clientID,id + ".old"),
                        review("list_tasks",row.clientID,id)] {
            #expect(throws:ComponentAdapterError.unavailable) {
                try invalid.validate(provider,tool:"get_task")
            }
        }
    }

    @Test func fiveIsolatedOriginsAndLegacyCallers() async throws {
        try await GmailMCPTests().loopback { peer in
            let calls: [(WorkspaceMCPProduct,String,String)] = [
                (.calendar,"get_event","eventId"), (.tasks,"get_task","taskId"),
                (.docs,"read_doc","documentId"), (.sheets,"get_spreadsheet","spreadsheetId"),
                (.slides,"read_presentation","presentationId")
            ]
            for (product,tool,key) in calls {
                let session = session(peer,product:product)
                let prior = peer.hits
                let endpoint = try ServiceEndpoint(official:product.url)
                await #expect(throws:ServiceTransportError.request) {
                    try await peer.transport.send(endpoint,url:endpoint.url(),method:"POST")
                }
                await #expect(throws:ComponentAdapterError.denied) {
                    try await peer.session("find").workspaceMCP(tool:tool,arguments:[:])
                }
                await #expect(throws:ComponentAdapterError.denied) {
                    try await session.workspaceMCP(tool:tool,arguments:[:])
                }
                #expect(peer.hits == prior)
                try peer.scenario(product == .calendar ? "sse" : "normal")
                let body = try await dispatch(session,product,tool,key:key)
                #expect(body == .object(["id":.string("selected")]))
                #expect(peer.hits == prior + ["server/discover","tools/list","tools/call"])
            }
        }
    }

    @Test func noEscalationOrFallbackOnDriftRevocationAndThrottling() async throws {
        try await GmailMCPTests().loopback { peer in
            let session = session(peer,product:.tasks)
            for mode in ["old","cursor","duplicate","drift","peerRPC","multiple","repeatKey"] {
                try peer.scenario(mode)
                await #expect(throws:(any Error).self) { try await dispatch(session,.tasks,"get_task") }
            }
            #expect(peer.calls == 0)
            for mode in ["challenge","blocked","credential"] {
                try peer.scenario(mode)
                await #expect(throws:(any Error).self) { try await dispatch(session,.tasks,"get_task") }
            }
            let quota = GmailProjectQuota(limit:5000)
            try peer.scenario("rate")
            await #expect(throws:GmailMCPError.rateLimited(17)) {
                try await dispatch(session,.tasks,"get_task",quota:quota)
            }
            let count = peer.hits.count
            await #expect(throws:GmailMCPError.rateLimited(nil)) {
                try await dispatch(session,.tasks,"get_task",quota:quota)
            }
            #expect(peer.hits.count == count)
            try peer.scenario("revoked")
            await #expect(throws:ComponentAdapterError.denied) { try await dispatch(session,.tasks,"get_task") }
            #expect(peer.calls == 5 && !peer.hits.contains("tools/call resume"))
        }
    }

    @Test func oneMutationAndReadbackOrUnknown() async throws {
        try await GmailMCPTests().loopback { peer in
            let write = session(peer,product:.tasks,write:true)
            _ = try await dispatch(write,.tasks,"complete_task")
            _ = try await dispatch(write,.tasks,"get_task")
            await #expect(throws:ComponentAdapterError.denied) { try await dispatch(write,.tasks,"complete_task") }
            #expect(write.possibleMutation && peer.calls == 2)
            let denied = session(peer,product:.tasks,write:true)
            try peer.scenario("blocked")
            await #expect(throws:ComponentAdapterError.denied) { try await dispatch(denied,.tasks,"complete_task") }
            #expect(!denied.possibleMutation)
            let lost = session(peer,product:.tasks,write:true)
            try peer.scenario("lost")
            await #expect(throws:ComponentAdapterError.unknown) { try await dispatch(lost,.tasks,"complete_task") }
            await #expect(throws:ComponentAdapterError.unknown) { try await dispatch(lost,.tasks,"complete_task") }
            #expect(lost.possibleMutation && peer.calls == 4)
        }
    }
}
#endif
