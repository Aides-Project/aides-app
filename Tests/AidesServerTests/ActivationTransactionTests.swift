#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct ActivationTransactionTests {
    private enum Injected: Error { case rollback }

    private func proposal(_ w: LegacyCalendarFixture, as device: UUID? = nil,
                          intent: CJ = .object([:])) async throws -> [String:CJ] {
        let state = await w.f.service.store.snapshot()
        let package = try #require(state.installed?[w.installation.uuidString])
        var request: [String:CJ] = [
            "workspaceID":.id(try #require(state.workspaceID)), "area":.id(w.area),
            "installation":.id(w.installation), "generation":.id(try #require(package.generation)),
            "version":.string(package.manifest.version), "revision":.int(try #require(state.contextRevision)),
            "activationVersion":.int(1), "hostCapabilities":HostCapability.advertisement,
            "presentationVersions":.array(NativePresentation.supported.map(CJ.int)), "intent":intent
        ]
        let preview = try await w.call("activationPreview", request, device:device)
        request["requestID"] = .id(UUID())
        request["digest"] = .string(try #require(preview["digest"]?.stringValue))
        return request
    }

    @Test func rollbackEverySaveAndFinalCommit() async throws {
        let w = try await LegacyCalendarFixture(joined:false)
        defer { w.f.cleanup() }
        let request = try await proposal(w)
        for step in ["membership","dataset","connector","view","widget","skill","layout","preferences","receipt","commit"] {
            await #expect(throws: Injected.self) {
                try await ActivationTransaction.$failure.withValue({ current in
                    if step == current { throw Injected.rollback }
                }) { try await w.call("activate", request) }
            }
            let live = await w.f.service.store.snapshot()
            let disk = try #require(try StateStore<ServerState>.readExisting(directory:w.registry.workspace))
            for state in [live,disk] {
                #expect(state.contextRevision == request["revision"]?.intValue)
                #expect(state.installed?.count == 1 && state.componentMembership.isEmpty)
                #expect(state.components.datasets.isEmpty && state.components.settings.isEmpty)
                #expect(state.bindings?.isEmpty != false && state.components.widgetLayout?.isEmpty != false)
                #expect(state.components.activationReceipts?.isEmpty != false)
                #expect(state.components.activationChoices?.isEmpty != false)
            }
        }
        await #expect(throws: (any Error).self) { try await w.call("activationReceipt", request) }
        let result = try await w.call("activate", request)
        #expect(result["datasets"]?.list.count == 1 && result["bindings"]?.list.count == 4)
    }

    @Test func concurrentDoubleClickAndLostResponseAcrossRestart() async throws {
        let w = try await LegacyCalendarFixture(joined:false)
        defer { w.f.cleanup() }
        let intent = CJ.object(["timeZone":.string("Pacific/Auckland")])
        let request = try await proposal(w, intent:intent)
        async let one = w.call("activate", request)
        async let two = w.call("activate", request)
        let (first,second) = try await (one,two)
        #expect(first == second)
        let reopened = try await AidesService(host:w.f.service.host)
        let snapshot = await reopened.store.snapshot()
        let fresh = OperationGateway(registry:w.registry)
        var query = request
        query["action"] = .string("activationReceipt")
        let result = try await fresh.manage(.object(query), device:w.f.peer, service:reopened)
        #expect(result == first)
        query["intent"] = nil
        let compact = try await fresh.manage(.object(query), device:w.f.peer, service:reopened)
        #expect(compact == first)
        await #expect(throws: (any Error).self) {
            try await fresh.manage(.object(query), device:w.f.owner, service:reopened)
        }
        for (key, value) in ["action":CJ.string("activate"), "area":.id(UUID()), "version":.string("0.0.0"),
                             "digest":.string("other"), "generation":.id(UUID()), "revision":.int(0),
                             "requestID":.id(UUID()), "intent":.object([:]), "intentWithSecret":.object([:])] {
            let forged = CJ.object(query.merging([key:value]) { _, replacement in replacement })
            await #expect(throws: (any Error).self) {
                try await fresh.manage(forged, device:w.f.peer, service:reopened)
            }
        }
        #expect(snapshot.contextRevision == (request["revision"]?.intValue ?? -2) + 1)
        #expect(snapshot.components.activationReceipts?.count == 1)
        #expect(snapshot.components.datasets.count == 1 && snapshot.bindings?.count == 4)
        let connector = try #require(snapshot.bindings?.first { $0.kind == .connector })
        #expect(snapshot.components.settings[connector.id]?["timeZone"] == .string("Pacific/Auckland"))
        let bytes = try AppJSON.encoder().encode(snapshot.components.activationReceipts)
        let record = String(decoding:bytes, as:UTF8.self)
        for key in ["Auckland","intent","operations","settings","tokenOwners","timeZone","hostCapabilities","fields"] {
            #expect(!record.contains(key))
        }
    }

    @Test func staleSecondClientAndForgedReceiptsDoNotGrantOrRejoin() async throws {
        let w = try await LegacyCalendarFixture(joined:false)
        defer { w.f.cleanup() }
        let peer = try await proposal(w)
        let owner = try await proposal(w, as:w.f.owner)
        async let one = try? w.call("activate", peer)
        async let two = try? w.call("activate", owner, device:w.f.owner)
        let (first,second) = await (one,two)
        try #require((first != nil) != (second != nil))
        let (request,device) = first != nil ? (peer,w.f.peer) : (owner,w.f.owner)
        let state = await w.f.service.store.snapshot()
        #expect(state.components.datasets.count == 1 && state.bindings?.count == 4)
        #expect(state.components.activationReceipts?.count == 1)
        let replacements: [[String:CJ]] = [
            ["digest":.string("other")], ["revision":.int(0)], ["requestID":.id(UUID())],
            ["intent":.object(["repair":.bool(true)])], ["generation":.id(UUID())],
            ["entries":.array([])], ["device":.id(device)], ["workspaceID":.id(UUID())]
        ]
        for fields in replacements {
            let tampered = request.merging(fields) { _, replacement in replacement }
            for action in ["activate","activationReceipt"] {
                await #expect(throws:(any Error).self) { try await w.call(action, tampered, device:device) }
            }
        }
        let leave = request.filter { ["area","installation","generation","workspaceID"].contains($0.key) }
        try await w.call("leave", leave)
        for action in ["activate","activationReceipt"] {
            await #expect(throws:(any Error).self) { try await w.call(action, request, device:device) }
        }
        let removed = await w.f.service.store.snapshot()
        #expect(removed.componentMembership.isEmpty && removed.bindings?.isEmpty != false)
        #expect(removed.components.datasets.count == 1)
    }

    @Test func strictNegotiationAndRepairedDeviceCannotInheritReceipt() async throws {
        let w = try await LegacyCalendarFixture(joined:false)
        defer { w.f.cleanup() }
        let request = try await proposal(w)
        let preview = request.filter { !["digest","requestID"].contains($0.key) }
        for change: [String:CJ] in [
            ["activationVersion":.int(2)], ["presentationVersions":.array([])],
            ["presentationVersions":.array([.int(2),.int(2)])], ["hostCapabilities":.null],
            ["project":.id(w.f.project.id)], ["grants":.array([])], ["manager":.id(w.installation)],
            ["intent":.object(["unexpected":.bool(true)])]
        ] {
            let invalid = preview.merging(change) { _, replacement in replacement }
            await #expect(throws:(any Error).self) { try await w.call("activationPreview", invalid) }
        }
        try await w.call("activate", request)
        try await w.f.service.store.update { state in
            state.tokenOwners = state.tokenOwners.filter { $0.value != w.f.peer }
            state.tokenOwners["replacement-test-session"] = w.f.peer
        }
        await #expect(throws:(any Error).self) { try await w.call("activationReceipt", request) }
        await #expect(throws:(any Error).self) { try await w.call("activate", request) }
        let compact = request.filter { $0.key != "intent" }
        await #expect(throws:(any Error).self) { try await w.call("activationReceipt", compact) }
    }
}
#endif
