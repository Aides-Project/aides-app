import AidesCore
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
