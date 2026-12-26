#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// The public CLI supplies independently validated archives and checks the
/// returned projections. Run via scripts/test-component-archives.mjs.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ARCHIVE_PARITY"] != nil))
struct ComponentArchiveParityTests {
    @Test func installedProjections() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["AIDES_ARCHIVE_PARITY"])
        let root = URL(filePath: base)
        let cases = try FileManager.default.contentsOfDirectory(atPath: base).sorted()
        try #require(!cases.isEmpty)
        for name in cases {
            do { try await check(root.appending(path: name)) }
            catch { Issue.record(error, "Archive case \(name)") }
        }
    }

    private func check(_ folder: URL) async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace: service.host.directory, testImports: true)
        let gateway = OperationGateway(registry: registry)
        func call(_ action: String, _ fields: [String:CJ], peer: Bool = false) async throws -> CJ {
            var payload = fields
            payload["action"] = .string(action)
            payload["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(payload), device: peer ? fixture.peer : fixture.owner, service: service)
        }
        let zip = try Data(contentsOf: folder.appending(path: "package.zip"))
        let encoded = CJ.string(zip.base64EncodedString())
        let normal = OperationGateway(registry: ComponentRegistry(workspace: registry.workspace))
        let before = await service.store.snapshot()
        let request = CJ.object(["action": .string("install"), "zip": encoded,
                                 "revision": .int(before.contextRevision ?? 0)])
        await #expect(throws: (any Error).self) {
            try await normal.manage(request, device: fixture.owner, service: service)
        }
        let response = try await call("install", ["zip": encoded, "hostCapabilities": HostCapability.advertisement])
        let key = try response.field("installation")
        let state = try #require(try StateStore<ServerState>.readExisting(directory: registry.workspace))
        let record = try #require(state.installed?[key])
        #expect(state.installed?.count == 1)
        #expect(record.generation == response["generation"]?.uuid)
        #expect(record.source == LocalImport.digest(zip))
        #expect(record.github == nil)
        #expect((state.bindings ?? []).isEmpty)
        try registry.verifyContents(record)
        let installed = registry.root.appending(path: record.directoryName)
        let files = try LocalImport(at: installed).files
        #expect(files.mapValues(LocalImport.digest) == record.hashes)
        let definitions = try #require(record.definitions)
        #expect(try PackageContract(files: files).validate().1 == definitions)
        for (kind, entry) in record.manifest.entries where kind == .view || kind == .widget {
            let page = try #require(definitions[entry.entry])
            try NativePresentation.validate(page)
            #expect(NativePresentation.accepts(page, capability: page["presentationVersion"]))
            #expect(NativePresentation.accepts(page, capability: nil) == (page["presentationVersion"] == nil))
        }
        let current = ["localeCapability": CJ.int(NativePresentation.localizedVersion),
                       "hostCapabilities": HostCapability.advertisement]
        let catalog = try await call("catalog", current)
        let peer = try await call("catalog", current, peer: true)
        #expect(peer["installations"] == catalog["installations"])
        let legacy = try await call("catalog", [:], peer: true)
        #expect(legacy["installations"]?.list.first?["locales"] == nil)
        let old = try await call("catalog", ["hostCapabilities": HostCapability.capabilities(for: "0.8.0")], peer: true)

        try record.requireClient(.object(current))
        for key in record.hostRequirements.objectValue?.keys.sorted() ?? [] {
            var unsupported = try #require(HostCapability.advertisement.objectValue)
            unsupported[key] = .int((record.hostRequirements[key]?.intValue ?? 0) + 1)
            let mismatch = CJ.object(["hostCapabilities": .object(unsupported)])
            #expect(throws: (any Error).self) { try record.requireClient(mismatch) }
            let incompatible = try state.componentCatalog(mismatch)
            #expect(incompatible["installations"]?.list.first?["upgradeClient"] == .bool(true))
        }

        if record.hostRequirements[HostCapability.ecosystemServices] != nil {
            let old = HostCapability.capabilities(for: "0.8.2")
            for peer in [false, true] {
                for advertised in [nil, old] as [CJ?] {
                    var fields = ["zip": encoded, "installation": CJ.string(key)]
                    fields["hostCapabilities"] = advertised
                    await #expect(throws: StorageError.self) { try await call("install", fields, peer: peer) }
                    let after = await service.store.snapshot()
                    #expect(after.installed?[key]?.generation == record.generation)
                    #expect(after.contextRevision == state.contextRevision)
                }
            }
        }

        // Every malformed replacement must leave the original generation intact.
        let rejected = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("reject-") }
        try #require(!rejected.isEmpty)
        for path in rejected {
            let data = try Data(contentsOf: folder.appending(path: path))
            #expect(throws: (any Error).self, "Swift decoder accepted \(path)") {
                let package = try ComponentArchive.unpack(data)
                _ = try PackageContract(files: package.files).validate()
            }
            let input: [String:CJ] = ["zip": .string(data.base64EncodedString()), "installation": .string(key),
                                      "hostCapabilities": HostCapability.advertisement]
            await #expect(throws: (any Error).self, "Accepted \(path)") { try await call("install", input) }
            let after = await service.store.snapshot()
            #expect(after.installed?[key]?.generation == record.generation)
            #expect(after.contextRevision == state.contextRevision)
        }
        try registry.verifyContents(record)

        // Exercise inventory detection on disk as well as the ZIP checks above.
        let manifest = installed.appending(path: "component.json")
        try Data("{}".utf8).write(to: manifest, options: .atomic)
        #expect(throws: (any Error).self) { try registry.verifyContents(record) }
        let damaged = try await call("catalog", current)
        #expect(damaged["installations"]?.list.first?["invalid"] == .bool(true))
        try #require(files["component.json"]).write(to: manifest, options: .atomic)
        try registry.verifyContents(record)
        let restored = try await call("catalog", current)
        #expect(restored["installations"] == catalog["installations"])
        _ = try await call("uninstall", ["installation": .string(key)], peer: true)
        let removed = try await call("catalog", current)
        #expect(removed["installations"] == .array([]))

        let result = CJ.object(["response": response, "catalog": catalog, "legacy": legacy, "old": old,
                                "definitions": .object(definitions), "hashes": .object(record.hashes.mapValues(CJ.string)),
                                "rejected": .int(rejected.count)])
        try JSONEncoder().encode(result).write(to: folder.appending(path: "projection.json"), options: .withoutOverwriting)
    }
}
#endif
