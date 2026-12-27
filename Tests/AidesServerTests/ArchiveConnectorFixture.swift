import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension ComponentManifest {
    /// Resolve the exact entry of an already validated archive. Never retry
    /// with a different directory if a declared entry is missing.
    func fixtureConnectorPath(_ id: String) throws -> String {
        let matches = (connectors ?? []).filter { $0.id == id }
        try #require(matches.count == 1)
        return try #require(matches.first).entry
    }
}

extension InstalledComponent {
    func fixtureConnector(_ id: String) throws -> CJ {
        let path = try manifest.fixtureConnectorPath(id)
        return try #require(definitions?[path])
    }
}

#if DEBUG
extension AidesService {
    /// Use the paired client route for real archives. New optional connectors
    /// still require wire negotiation even if the test grants only a local one.
    /// Keep the legacy ComponentEdit installer unchanged for old-client tests.
    @discardableResult
    func installFixtureArchive(_ archive: LocalImport, as device: UUID) async throws -> UUID {
        let token = UUID()
        try archive.stage(in: host.directory, id: token)
        let registry = ComponentRegistry(workspace: host.directory, testImports: true)
        let before = await store.snapshot()
        let result = try await OperationGateway(registry: registry).manage(.object([
            "action": .string("install"), "token": .id(token), "revision": .int(before.contextRevision ?? 0),
            "hostCapabilities": HostCapability.advertisement
        ]), device: device, service: self)
        return try result.identifier("installation")
    }
}
#endif
