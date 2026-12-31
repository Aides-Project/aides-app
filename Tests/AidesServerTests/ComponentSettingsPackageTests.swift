#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Exercises the authoring example with the same host entry points as two paired clients.
struct ComponentSettingsPackageTests {
    private func example() throws -> LocalImport {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentSettings")
        let paths = ["component.json", "connectors/reading.json", "views/guide.json",
                     "locales/en.json", "locales/zh-Hans.json"]
        return LocalImport(source: "test", files: try Dictionary(uniqueKeysWithValues: paths.map {
            ($0, try Data(contentsOf: dir.appending(path: $0)))
        }))
    }

    @Test func declarationAndValuesHaveSeparateChecks() throws {
        let package = try example()
        let (_, definitions) = try PackageContract(files: package.files).validate()
        let connector = try #require(definitions["connectors/reading.json"])
        let schema = try #require(connector["configuration"])
        let fields = try #require(schema["properties"]?.objectValue)
        #expect(fields.count == 12)
        try ComponentSchema.check(.object(["libraryID": .string("007")]), schema)
        let values: [String: CJ] = [
            "libraryID": .string("007"), "showNotes": .bool(false), "threshold": .int(-30),
            "ratio": .number(0.75), "price": .string("12.50"), "style": .string("A4"),
            "columns": .array([.string("ISBN"), .string("DOI")]), "labels": .array([.string("日记")]),
            "onDay": .string("2028-02-29"), "atTime": .string("2028-02-29T08:30:00Z")
        ]
        try ComponentSchema.check(.object(values), schema)
        for (key, bad) in [
            ("libraryID", CJ.int(7)), ("threshold", .number(1.5)), ("threshold", .int(-31)),
            ("ratio", .number(1.01)), ("price", .string("12.500")), ("style", .string("B5")),
            ("columns", .array([.string("other")])), ("labels", .array([.string("")])),
            ("onDay", .string("2027-02-29")), ("atTime", .string("2028-02-29")), ("extra", .bool(true))
        ] {
            var invalid = values
            invalid[key] = bad
            #expect(throws: StorageError.self) { try ComponentSchema.check(.object(invalid), schema) }
        }
        #expect(throws: StorageError.self) { try ComponentSchema.check(.object([:]), schema) }
        for (key, bad) in [("order", CJ.int(1)), ("optionLabels", .array([])), ("format", .string("connection"))] {
            var files = package.files
            var spec = try #require(fields["libraryID"]?.objectValue)
            spec[key] = bad
            var properties = fields
            properties["libraryID"] = .object(spec)
            var config = try #require(schema.objectValue)
            config["properties"] = .object(properties)
            var body = try #require(connector.objectValue)
            body["configuration"] = .object(config)
            files["connectors/reading.json"] = try JSONEncoder().encode(CJ.object(body))
            #expect(throws: (any Error).self) { try PackageContract(files: files).validate() }
        }
    }

    @Test func hostProjectsReviewsAndPersistsTheSelectedEntry() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        let gateway = OperationGateway(registry: registry)
        let package = try example()
        try await f.service.store.update {
            try registry.install(package, state: &$0)
            $0.contextRevision = 0
        }
        let area = CJ.id(try #require(f.chat.areaID))
        let query = CJ.object(["area": area, "action": .string("catalog"),
                              "localeCapability": .int(NativePresentation.localizedVersion)])
        let catalog = try await gateway.manage(query, device: f.peer, service: f.service)
        let item = try #require(catalog["installations"]?.list.first)
        let connector = try #require(item["connectors"]?["reading"])
        #expect(connector["configuration"]?["properties"]?["libraryID"]?["title"] == .string("@l10n:field.library"))
        #expect(item["locales"]?["zh-Hans"]?["field.library"] == .string("图书馆编号"))
        #expect(connector["operations"]?.list.first?["input"]?["properties"]?["limit"]?["default"] == .int(5))
        let base: [String: CJ] = [
            "action": .string("activationPreview"), "activationVersion": .int(1), "area": area,
            "workspaceID": try #require(catalog["workspaceID"]), "installation": try #require(item["id"]),
            "generation": try #require(item["generation"]), "version": try #require(item["manifest"]?["version"]),
            "revision": try #require(catalog["revision"]), "hostCapabilities": HostCapability.advertisement,
            "presentationVersions": .array(NativePresentation.supported.map(CJ.int))
        ]
        func preview(_ configuration: CJ) -> [String: CJ] {
            var fields = base
            fields["intent"] = .object(["configurations": .object(["connector:reading": configuration])])
            return fields
        }
        let bad = CJ.object(preview(.object(["libraryID": .int(7)])))
        await #expect(throws: (any Error).self) { try await gateway.manage(bad, device: f.peer, service: f.service) }
        let edited = CJ.object(["libraryID": .string("007"), "threshold": .int(-4), "showNotes": .bool(false),
                                "style": .string("A5"), "columns": .array([.string("ISBN")]), "ratio": .number(0.5)])
        var request = preview(edited)
        let review = try await gateway.manage(.object(request), device: f.peer, service: f.service)
        let before = await f.service.store.snapshot()
        #expect(before.bindings?.isEmpty != false && before.components.settings.isEmpty)
        request["action"] = .string("activate")
        request["digest"] = .string(try #require(review["digest"]?.stringValue))
        request["requestID"] = .id(UUID())
        _ = try await gateway.manage(.object(request), device: f.peer, service: f.service)
        let reopened = try await AidesService(host: f.service.host)
        let after = try await gateway.manage(query, device: f.owner, service: reopened)
        let rows = try #require(after["bindings"]?.arrayValue)
        let sources = rows.filter { $0["entry"] == .string("reading") && $0["kind"] == .string("connector") }
        #expect(sources.count == 1)
        #expect(sources.first?["configuration"] == edited)
        #expect(rows.filter { $0["entry"] != .string("reading") }.allSatisfy { $0["configuration"] == nil })
        #expect(after["rules"]?.list.isEmpty == true)
    }
}
#endif
