#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DriveAgentConsentTests {
    typealias Client = GoogleDriveLoginTests.Client
    typealias Picker = GoogleDriveAgentPickerTests
    static let start = "googleDriveAgentPickerStart"
    static let finish = "googleDriveAgentPickerFinish"
    static let cancel = "googleDriveAgentPickerCancel"

    private func scope(_ client: Client) async throws -> [String:CJ] {
        try await client.f.service.store.update { state in
            state.components.areaMembers?[client.f.area.id]?.append(client.installation.uuidString)
        }
        return ["installation":.id(client.installation),"area":.id(client.f.area.id),
                "hostCapabilities":HostCapability.advertisement,
                "revision":.int(await client.f.service.store.snapshot().contextRevision ?? 0)]
    }

    private func begin(_ client: Client, _ fields: [String:CJ], denied: Bool = false) async throws -> [String:CJ] {
        var payload = fields
        payload["port"] = .int(50123)
        let response = try await client.call(Self.start,payload)
        let url = try #require(URLComponents(string:response.field("authorization")))
        let state = try #require(url.queryItems?.first(where:{ $0.name == "state" })?.value)
        let result = denied ? "&error=access_denied" : Picker.callback + "&authuser=1"
        payload["port"] = nil
        payload["flow"] = .id(try response.identifier("flow"))
        payload["response"] = .string(Picker.path + "?state=" + state + result)
        return payload
    }

    @Test func unboundSubmissionRejectsCrossDeviceReplayAndLeavesNothingLinked() async throws {
        try await GmailTests().loopback { peer in
            let client = try await Client(peer.root)
            let fields = try await scope(client)
            try peer.scenario("agent-picker")
            await #expect(throws:ComponentAdapterError.unavailable) { try await begin(client,fields) }
            try await GoogleDriveAgentReview.$installed.withValue(Picker.review) {
                let coordinator = OAuthCoordinator(transport:peer.transport)
                try await OAuthCoordinator.$current.withValue(coordinator) {
                    let profile = try await client.discover(.agent)["profiles"]?.list.first { $0["id"] == .string("googledriveagent") }
                    #expect(profile?["pickerEnabled"] == .bool(true))
                    #expect(profile?["pickerClientID"] == .string(Picker.review.clientID))
                    let before = await client.f.service.store.snapshot()
                    let payload = try await begin(client,fields)
                    var forged = payload
                    forged["connection"] = .id(UUID())
                    await #expect(throws:ComponentAdapterError.invalid) { try await client.call(Self.finish,forged) }
                    var other = payload
                    other["workspaceID"] = .id(client.workspace)
                    await #expect(throws:ComponentAdapterError.denied) { try await client.f.manage(Self.finish,other) }
                    #expect(try await client.call(Self.finish,payload) == .object(["submitted":.bool(true)]))
                    await #expect(throws:ComponentAdapterError.denied) { try await client.call(Self.finish,payload) }
                    let after = await client.f.service.store.snapshot()
                    #expect(before.contextRevision == after.contextRevision && after.components.connections.isEmpty)
                    #expect(after.accounts.links.isEmpty && after.bindings?.isEmpty != false)
                    let serialized = try JSONEncoder().encode(after)
                    for marker in ["synthetic-code","shared-id","temporary-agent-picker","picked_file_ids","code_verifier"] {
                        #expect(serialized.range(of:Data(marker.utf8)) == nil)
                    }
                    let rejected = try await begin(client,fields,denied:true)
                    #expect(try await client.call(Self.finish,rejected) == .object(["denied":.bool(true)]))
                    var cancelled = try await begin(client,fields)
                    let late = cancelled
                    cancelled["response"] = nil
                    _ = try await client.call(Self.cancel,cancelled)
                    await #expect(throws:ComponentAdapterError.denied) { try await client.call(Self.finish,late) }
                    try peer.scenario("agent-picker-rejected")
                    let failure = try await begin(client,fields)
                    await #expect(throws:(any Error).self) { try await client.call(Self.finish,failure) }
                    try peer.scenario("agent-picker")
                    await #expect(throws:ComponentAdapterError.denied) { try await client.call(Self.finish,failure) }
                    let retry = try await begin(client,fields)
                    #expect(try await client.call(Self.finish,retry) == .object(["submitted":.bool(true)]))
                }
            }
        }
    }

    @Test func revocationAndUntrustedInstallationsBlockTheGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try await GoogleDriveAgentReview.$installed.withValue(Picker.review) {
            let outsider = try await Client(root.appending(path:"untrusted"),official:false)
            let untrusted = try await scope(outsider)
            await #expect(throws:ComponentAdapterError.denied) { try await begin(outsider,untrusted) }
            let client = try await Client(root)
            let fields = try await scope(client)
            for key in ["connection","subject","entry","selector","selectedID","identity","scopes","picked_file_ids"] {
                var bad = fields
                bad[key] = .string("injected")
                await #expect(throws:ComponentAdapterError.invalid) { try await begin(client,bad) }
            }
            var old = fields
            old["hostCapabilities"] = .object([:])
            await #expect(throws:StorageError.self) { try await begin(client,old) }
            let expiring = DriveAgentConsent(lifetime:.seconds(1))
            var request = fields
            request["action"] = .string(Self.start)
            request["workspaceID"] = .id(client.workspace)
            request["port"] = .int(50123)
            let challenge = try await expiring.manage(.object(request),gateway:client.gateway,
                device:client.f.remote.id,service:client.f.service)
            let query = try #require(URLComponents(string:challenge.field("authorization"))?.queryItems)
            let state = try #require(query.first(where:{ $0.name == "state" })?.value)
            request["action"] = .string(Self.finish)
            request["port"] = nil
            request["flow"] = challenge["flow"]
            request["response"] = .string(Picker.path + "?state=" + state + "&error=access_denied")
            try await Task.sleep(for:.milliseconds(1100))
            await #expect(throws:ComponentAdapterError.denied) {
                try await expiring.manage(.object(request),gateway:client.gateway,device:client.f.remote.id,service:client.f.service)
            }
            let withdrawn = try await begin(client,fields,denied:true)
            await GoogleDriveAgentReview.$installed.withValue(nil) {
                await #expect(throws:ComponentAdapterError.unavailable) { try await client.call(Self.finish,withdrawn) }
            }
            let removed = try await begin(client,fields,denied:true)
            let before = await client.f.service.store.snapshot()
            let generation = try #require(before.installed?[client.installation.uuidString]?.generation)
            var membership: [String:CJ] = ["installation":.id(client.installation),"area":.id(client.f.area.id),
                                            "generation":.id(generation),"revision":.int(before.contextRevision ?? 0)]
            _ = try await client.call("leave",membership)
            await #expect(throws:ComponentAdapterError.denied) { try await client.call(Self.finish,removed) }
            membership["revision"] = .int(await client.f.service.store.snapshot().contextRevision ?? 0)
            _ = try await client.call("join",membership)
            await #expect(throws:ComponentAdapterError.denied) { try await client.call(Self.finish,removed) }
            var current = fields
            current["revision"] = .int(await client.f.service.store.snapshot().contextRevision ?? 0)
            let invalidated = try await begin(client,current,denied:true)
            await OAuthCoordinator.current.invalidate(store:client.f.service.store,device:client.f.owner.id)
            await #expect(throws:ComponentAdapterError.denied) { try await client.call(Self.finish,invalidated) }
            let revoked = try await begin(client,current,denied:true)
            try await client.f.service.store.update { $0.app.devices.removeAll { $0.id == client.f.remote.id } }
            await #expect(throws:(any Error).self) { try await client.call(Self.finish,revoked) }
        }
    }
}
#endif
