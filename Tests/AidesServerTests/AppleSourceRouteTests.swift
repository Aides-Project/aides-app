import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

private struct ApplePair {
    let fixture: AppleSourceFixture
    let workspace: UUID
    let session = UUID()
    var service: AidesService { fixture.f.service }

    init(_ f: OperationFixture) async throws {
        fixture = try await AppleSourceFixture(f)
        workspace = try #require(await f.service.store.snapshot().workspaceID)
        let capabilities = AppleCapabilities(os: "macOS fixture", version: "0.8.1", session: .interactive,
            services: [.init(profile: "apple.calendar", access: .notDetermined, operations: ["list"])])
        _ = try await receive(.register, capabilities: capabilities)
    }

    @discardableResult
    func receive(_ action: AppleBridgeCall.Action, capabilities: AppleCapabilities? = nil,
                 ticket: UUID? = nil, lease: UUID? = nil, result: AppleResult? = nil) async throws -> AppleBridgeReply {
        try await AppleBroker.shared.receive(AppleBridgeCall(action, workspace: workspace, session: session,
            capabilities: capabilities, ticket: ticket, lease: lease, result: result), from: fixture.f.owner, in: service.store)
    }

    func manage(_ input: CJ, from device: UUID? = nil) async throws -> CJ {
        try await OperationGateway(registry: fixture.registry).manage(input, device: device ?? fixture.f.peer, service: service)
    }

    func begin() async throws -> (UUID, AppleBridgeReply) {
        let input = fixture.request(fixture.scope, state: await service.store.snapshot())
        let response = try await manage(input)
        let id = try response.identifier("ticket")
        for _ in 0..<60 {
            if let ticket = try await receive(.poll).ticket {
                let claim = try await receive(.claim, ticket: ticket)
                #expect(claim.invocation?.id == id)
                #expect(claim.invocation?.origin == fixture.f.peer)
                #expect(claim.invocation?.target == fixture.f.owner)
                #expect(claim.invocation?.authorization == true)
                try await receive(.check, ticket: ticket, lease: claim.lease)
                return (id, claim)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw AppleFailure.timeout
    }

    func grants(_ actor: UUID, profiles: [String] = ["apple.calendar"]) async throws -> [CJ] {
        let result = try await manage(.object(["action": .string("appleGrants"), "workspaceID": .id(workspace),
            "profiles": .array(profiles.map(CJ.string))]), from: actor)
        #expect(result["workspaceID"] == .id(workspace))
        return result["grants"]?.list ?? []
    }

    func poll(_ id: UUID, actor: UUID? = nil) async throws -> CJ {
        try await manage(.object(["action": .string("applePoll"), "workspaceID": .id(workspace),
                                  "ticket": .id(id)]), from: actor)
    }
}

struct AppleSourceRouteTests {
    @Test func pairedSelectionExposesTheHandleOnlyToItsOwnerAndCanBeRevokedOffline() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let pair = try await ApplePair(f)
        let (id, claim) = try await pair.begin()
        await #expect(throws: (any Error).self) { try await pair.poll(id, actor: f.owner) }
        try await pair.receive(.complete, ticket: claim.ticket, lease: claim.lease,
            result: .init(value: .object(["resourceID": .string("fixture-handle"), "label": .string("Demo")])))
        for _ in 0..<30 {
            if try await pair.poll(id)["label"] == .string("Demo") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let ready = try await pair.poll(id)
        #expect(ready["label"] == .string("Demo") && ready["resourceID"] == nil)
        #expect(try await pair.grants(f.peer).isEmpty)
        #expect(try await pair.grants(f.owner, profiles: ["apple.files"]).isEmpty)
        let retention = try await pair.grants(f.owner)
        #expect(retention.count == 1 && retention.first?["resource"] == .string("fixture-handle"))
        var raw = pair.fixture.scope
        raw["appleTicket"] = .id(id)
        let commit: CJ = .object(["action": .string("bind"), "binding": .object(raw),
            "hostCapabilities": HostCapability.advertisement, "revision": .int(0)])
        let service = AppleServiceStatus(profile: "apple.calendar", access: .authorized, operations: ["list"])
        try await pair.receive(.poll, capabilities: .init(os: "macOS fixture", version: "0.8.1",
                                                       session: .locked, services: [service]))
        await #expect(throws: (any Error).self) { try await pair.manage(commit) }
        #expect(await f.service.store.snapshot().contextRevision == 0)
        try await pair.receive(.poll, capabilities: .init(os: "macOS fixture", version: "0.8.1",
                                                       session: .interactive, services: [service]))
        _ = try await pair.manage(commit)
        #expect(try await pair.grants(f.owner) == retention)
        await #expect(throws: (any Error).self) { try await pair.poll(id) }
        try await pair.receive(.disconnect)
        let current = try #require(await f.service.store.snapshot().bindings?.last)
        #expect(current.id == claim.invocation?.binding && current.generation == claim.invocation?.generation)
        raw["appleTicket"] = nil
        raw["id"] = .id(current.id)
        raw["version"] = .int(current.version)
        raw["enabled"] = .bool(false)
        _ = try await pair.manage(.object(["action": .string("bind"), "binding": .object(raw),
            "hostCapabilities": HostCapability.advertisement, "revision": .int(1)]))
        #expect(try await pair.grants(f.owner).isEmpty)
        #expect(await f.service.store.snapshot().components.settings[current.id]?["apple"] == nil)
    }

    @Test func revokingEitherParticipantFencesAnOpenPickerEvenAfterSameNameRePairing() async throws {
        for revokeOrigin in [false, true] {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            let pair = try await ApplePair(f)
            let (id, claim) = try await pair.begin()
            let removed = revokeOrigin ? f.peer : f.owner
            let survivor = revokeOrigin ? f.owner : f.peer
            _ = try await pair.service.revoke(removed, deviceID: survivor)
            let replacement = try await pair.service.pair(code: pair.service.host.createInvite(),
                                                          name: revokeOrigin ? "Peer" : "Host").deviceID
            #expect(replacement != removed)
            await #expect(throws: (any Error).self) {
                try await pair.receive(.check, ticket: claim.ticket, lease: claim.lease)
            }
            await #expect(throws: (any Error).self) {
                try await pair.receive(.complete, ticket: claim.ticket, lease: claim.lease,
                    result: .init(value: .object(["resourceID": .string("late"), "label": .string("Demo")])))
            }
            for actor in [survivor, replacement] {
                await #expect(throws: (any Error).self) { try await pair.poll(id, actor: actor) }
                #expect(try await pair.grants(actor).isEmpty)
            }
            let state = await pair.service.store.snapshot()
            #expect(state.context.appleChoices[id] == nil)
            #expect(state.bindings?.isEmpty != false)
            if revokeOrigin { try await pair.receive(.disconnect) }
        }
    }

    @Test func cancellingTheRequestRejectsALateNativePickerReply() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let pair = try await ApplePair(f)
        let (id, claim) = try await pair.begin()
        let cancel: CJ = .object(["action": .string("appleCancel"), "workspaceID": .id(pair.workspace), "ticket": .id(id)])
        await #expect(throws: (any Error).self) { try await pair.manage(cancel, from: f.owner) }
        _ = try await pair.manage(cancel)
        await #expect(throws: (any Error).self) {
            try await pair.receive(.complete, ticket: claim.ticket, lease: claim.lease,
                result: .init(value: .object(["resourceID": .string("late"), "label": .string("Late")])))
        }
        await #expect(throws: (any Error).self) { try await pair.poll(id) }
        #expect(try await pair.grants(f.owner).isEmpty)
        try await pair.receive(.disconnect)
    }
}
