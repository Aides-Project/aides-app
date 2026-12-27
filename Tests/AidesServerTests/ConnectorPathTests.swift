import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ConnectorPathTests {
    private struct Vector: Decodable {
        let id: String
        let valid: Bool
        let files: [String: String]
        var bytes: [String: Data] { files.mapValues { Data($0.utf8) } }
    }

    /// Byte-for-byte copy of components/conformance/connector-paths.json.
    private func vectors() throws -> [Vector] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentContract/connector-paths.json")
        return try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
    }

    @Test func pathRulesMatchCLIAndHostVersionStillApplies() throws {
        let rows = try vectors()
        #expect(rows.count >= 24)
        #expect(HostCapability.widgetsAndConnectorsMinimum == "0.8.6")
        #expect(try !PackageContract.supports(HostCapability.widgetsAndConnectorsMinimum, host: "0.8.5"))
        #if DEBUG
        #expect(try PackageContract.supports(HostCapability.widgetsAndConnectorsMinimum))
        #else
        #expect(HostCapability.componentVersion == AidesVersion.current)
        #endif
        for row in rows {
            let bytes = row.bytes
            let manifest = try PackageJSON.decode(try #require(bytes["component.json"]), path: "component.json")
            let paths = try? ComponentConnectorPaths(manifest: manifest, files: bytes)
            #expect((paths != nil) == row.valid, "paths: \(row.id)")
            let supported = try PackageContract.supports(manifest.field("minAidesVersion"))
            let expected = row.valid && supported
            #expect(((try? ComponentMessages.preflight(bytes)) != nil) == expected, "preview: \(row.id)")
            let validated = try? PackageContract(files: bytes).validate()
            #expect((validated != nil) == expected, "install: \(row.id)")
            if row.id == "plural" {
                #expect(paths?.scripts == ["connectors/scripts/demo.js"])
                #expect(paths?.definitions.count == 2)
            }
        }
    }

    #if DEBUG
    @Test func installsOriginalBytesAndRejectsMixedRootWithoutPublishing() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        var state = ServerState()
        let rows = try vectors()
        for id in ["legacy", "plural", "none"] {
            let files = try #require(rows.first { $0.id == id }).bytes
            let batch = LocalImport(source: id, files: files)
            try registry.install(batch, state: &state)
            let record = try #require(state.installed?.values.first { $0.source == id })
            let folder = registry.root.appending(path: record.directoryName)
            try registry.verifyContents(record)
            #expect(try LocalImport(at: folder).files == files)
            #expect(record.hashes == files.mapValues(LocalImport.digest))
            if id == "legacy" {
                let second = folder.appending(path: "connectors")
                try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
                #expect(throws: StorageError.self) { try LocalImport(at: folder) }
                try FileManager.default.removeItem(at: second)
            }
        }
        let before = state.installed?.mapValues(\.generation)
        let names = try FileManager.default.contentsOfDirectory(atPath: registry.root.path).sorted()
        for row in rows where !row.valid {
            let batch = LocalImport(source: row.id, files: row.bytes)
            #expect(throws: (any Error).self, "\(row.id)") { try registry.install(batch, state: &state) }
            #expect(state.installed?.mapValues(\.generation) == before)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: registry.root.path).sorted() == names)
    }
    #endif
}
