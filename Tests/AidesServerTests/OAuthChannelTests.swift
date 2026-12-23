import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthChannelTests {
    // SDK-generated archive and public review. Only the validity window and
    // ephemeral test signature change at runtime.
    private actor Mirror {
        private let catalog: Data
        private let archive: Data
        private var channel: Data?
        private(set) var requests: [String] = []

        init(_ signer: OAuthDeliveryTests.Signer) throws {
            let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "Fixtures/OAuthService")
            archive = try Data(contentsOf: directory.appending(path: "demo-1.0.0.zip"))
            let entry = try JSONDecoder().decode(CJ.self, from: Data(contentsOf: directory.appending(path: "entry.json")))
            let clock = ISO8601DateFormatter()
            catalog = try signer.sign(["schemaVersion": .int(2), "revision": .int(1),
                                       "issuedAt": .string(clock.string(from: .now)),
                                       "expiresAt": .string(clock.string(from: Date.now.addingTimeInterval(86400))),
                                       "entries": .array([entry])])
            channel = try signer.document(1)
        }

        func publish(_ document: Data?) { channel = document }

        func fetch(_ path: String) async throws -> Data {
            requests.append(path)
            switch path {
            case "https://registry.aides.dev/oauth/v1/index.json":
                try await Task.sleep(for: .milliseconds(50))
                guard let channel else { throw URLError(.notConnectedToInternet) }
                return channel
            case "https://registry.aides.dev/v2/index.json": return catalog
            case "https://registry.aides.dev/packages/demo/1.0.0/demo-1.0.0.zip": return archive
            default: throw URLError(.badURL)
            }
        }
    }

    static func install(_ signer: OAuthDeliveryTests.Signer, service: AidesService, device: UUID) async throws -> InstalledComponent {
        let mirror = try Mirror(signer)
        let source = ComponentDistribution(keys: signer.keys, fetch: { try await mirror.fetch($0) })
        return try await install(source, service: service, device: device)
    }

    static func install(_ source: ComponentDistribution, service: AidesService, device: UUID) async throws -> InstalledComponent {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
        let index = try await gateway.manage(.object(["action": .string("index"), "hostCapabilities": HostCapability.advertisement]),
                                             device: device, service: service, distribution: source)
        let reviewed = try #require(index["entries"]?.list.first)
        var request: [String:CJ] = ["action": .string("install"), "catalogEntry": reviewed, "delivery": .string("registry"),
                                    "hostCapabilities": HostCapability.advertisement]
        for key in ["workspaceID", "deviceID", "catalogRevision", "registryVersion", "revision"] { request[key] = index[key] }
        let receipt = try await gateway.manage(.object(request), device: device, service: service, distribution: source)
        let installation = try receipt.identifier("installation")
        let state = await service.store.snapshot()
        return try #require(state.installed?[installation.uuidString])
    }

    @Test func installManualTrustMaintenanceAndExplicitRefresh() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let signer = OAuthDeliveryTests.Signer()
        let mirror = try Mirror(signer)
        let distribution = ComponentDistribution(keys: signer.keys, fetch: { try await mirror.fetch($0) })
        let package = try await Self.install(distribution, service: f.service, device: f.device.id)
        let state = await f.service.store.snapshot()
        let id = try #require(package.installation)
        #expect(state.oauthAvailability(installation: id, entry: "demo") == "available")
        #expect(state.oauthAvailability(installation: id, entry: "other") == nil)
        #expect(state.oauthAvailability(installation: UUID(), entry: "demo") == nil)
        #expect(state.oauthIdentity("demo")?.profile.matches(package) == true)
        #expect(state.oauthEpoch("demo") == 1)
        #expect(await mirror.requests.filter { $0 == ComponentDistribution.oauthURL }.count == 1)
        _ = try await f.perform("policy", ["installation": .string(package.storageKey), "updatePolicy": .string("manual")])
        let prior = await mirror.requests.count
        try await mirror.publish(signer.document(2, fields: ["status": .string("withdrawn")]))
        let start = ContinuousClock.now
        @Sendable func background() async throws -> [CJ] {
            try await f.service.componentUpdates.scan(.periodic, service: f.service, gateway: f.gateway,
                                                       distribution: distribution, now: start)
        }
        async let one = background()
        async let two = background()
        let both = try await [one, two]
        #expect(both == [[], []])
        #expect(state.oauthAvailability(installation: id, entry: "demo") == "withdrawn")
        #expect(state.oauthProfiles.isEmpty)
        _ = try await background()
        _ = try await f.gateway.checkUpdates(device: f.device.id, service: f.service, distribution: distribution, cachedOnly: true)
        #expect(await mirror.requests.dropFirst(prior).elementsEqual([ComponentDistribution.oauthURL]))
        func explicit() async throws -> CJ {
            try await f.gateway.checkUpdates(device: f.device.id, service: f.service, distribution: distribution, fresh: true)
        }
        try await mirror.publish(signer.document(3, profile: 1))
        let blocked = try await explicit()
        #expect(blocked["oauthRefresh"] == .string("rejected"))
        #expect(state.oauthProfiles.isEmpty)
        try await mirror.publish(signer.document(3))
        let accepted = try await explicit()
        #expect(accepted["oauthRefresh"] == .string("accepted"))
        #expect(state.oauthEpoch("demo") == 3)
        await mirror.publish(nil)
        let offline = try await explicit()
        #expect(offline["oauthRefresh"] == .string("offline"))
        #expect(offline["oauthStatus"] == .string("available"))
        #expect(state.oauthEpoch("demo") == 3)
        #expect(state.oauthAvailability(installation: id, entry: "demo") == "available")
        try await mirror.publish(signer.document(4, fields: ["status": .string("disabled")]))
        _ = try await explicit()
        #expect(state.oauthAvailability(installation: id, entry: "demo") == "disabled")
        try await mirror.publish(signer.document(5, fields: ["minimumCapability": .int(2)]))
        _ = try await explicit()
        #expect(state.oauthAvailability(installation: id, entry: "demo") == "incompatible")
        try await mirror.publish(signer.document(6, fields: ["repositoryID": .int(999)]))
        _ = try await explicit()
        #expect(state.oauthAvailability(installation: id, entry: "demo") == "unregistered")
        #expect(await f.service.store.snapshot().installed?[package.storageKey]?.generation == package.generation)
    }
}
