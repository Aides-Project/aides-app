#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Two paired principals, but only the peer has registered a device profile.
/// Replay the previous manual setup through the gateway, without a data grant.
/// Never fall back to a development manifest or to a user's installed package.
struct LegacyCalendarFixture {
    let f: OperationFixture
    let area: UUID
    let registry: ComponentRegistry
    let installation: UUID
    let connector: ComponentBinding?
    let widget: ComponentBinding?

    init(joined: Bool = true) async throws {
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"])
        let file = URL(fileURLWithPath: root).appending(path: "comp-calendar/dist/calendar-1.3.0.zip")
        let data = try Data(contentsOf: file)
        try #require(LocalImport.digest(data) == "e104065c3275747caf589a3bbe8562e07176897a819cd248cdba3efd949eb4ee")

        let fixture = try await OperationFixture()
        do {
            f = fixture
            area = try #require(fixture.chat.areaID)
            registry = ComponentRegistry(workspace: fixture.service.host.directory, testImports: true)
            try await fixture.service.store.update { $0.contextRevision = 0 }
            let workspace = try #require(await fixture.service.store.snapshot().workspaceID)
            var register = DeviceCall(.register, workspace: workspace)
            register.profile = DeviceProfile(fixture.peer, alias: "Peer", enabled: false, description: .init(family: .book))
            _ = try await fixture.service.deviceCall(register, device: fixture.peer)

            let receipt = try await Self.send("install", ["zip": .string(data.base64EncodedString())],
                                              registry, fixture.service, fixture.peer)
            let id = try receipt.identifier("installation")
            installation = id
            let installed = await fixture.service.store.snapshot()
            let package = try #require(installed.installed?[id.uuidString])
            try registry.verifyContents(package)
            guard joined else {
                connector = nil
                widget = nil
                return
            }

            let scope: [String: CJ] = ["area": .id(area), "installation": .id(installation)]
            var member = scope
            member["workspaceID"] = .id(workspace)
            member["generation"] = receipt["generation"]
            _ = try await Self.send("join", member, registry, fixture.service, fixture.peer)

            var source = scope
            source["entry"] = .string("calendar")
            source["kind"] = .string("connector")
            source["operations"] = .array(["list", "commit", "agenda", "schedule"].map(CJ.string))
            source["timeZone"] = .string("UTC")
            _ = try await Self.send("bind", ["binding": .object(source)], registry, fixture.service, fixture.peer)
            let connected = await fixture.service.store.snapshot()
            let binding = try #require(connected.bindings?.first { $0.kind == .connector })
            connector = binding

            var card = scope
            card["entry"] = .string("agenda")
            card["kind"] = .string("widget")
            card["connector"] = .id(binding.id)
            _ = try await Self.send("bind", ["binding": .object(card)], registry, fixture.service, fixture.peer)
            let configured = await fixture.service.store.snapshot()
            let legacy = try #require(configured.bindings?.first { $0.kind == .widget })
            // Today's bind route initializes new cards as hidden. Reproduce the
            // pre-layout store for upgrade tests without changing live behavior.
            try #require(configured.components.widgetLayout?[legacy.id]?["hidden"] == .bool(true))
            try await fixture.service.store.update { state in
                state.components.widgetLayout = connected.components.widgetLayout
                state.components.widgetRevision = connected.components.widgetRevision
                state.components.widgetAreaRevisions = connected.components.widgetAreaRevisions
            }
            widget = legacy
        } catch {
            fixture.cleanup()
            throw error
        }
    }

    @discardableResult
    func call(_ action: String, _ fields: [String: CJ] = [:], device: UUID? = nil) async throws -> CJ {
        try await Self.send(action, fields, registry, f.service, device ?? f.peer)
    }

    private static func send(_ action: String, _ fields: [String: CJ], _ registry: ComponentRegistry,
                             _ service: AidesService, _ device: UUID) async throws -> CJ {
        var request = fields
        request["action"] = .string(action)
        if request["revision"] == nil { request["revision"] = .int(await service.store.snapshot().contextRevision ?? 0) }
        if ["catalog", "bind", "page", "invoke", "activationPreview", "activate"].contains(action),
           request["hostCapabilities"] == nil {
            request["hostCapabilities"] = HostCapability.advertisement
        }
        return try await OperationGateway(registry: registry).manage(.object(request), device: device, service: service)
    }
}
#endif
