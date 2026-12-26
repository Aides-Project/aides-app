import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Shared with the component Schema and CLI in conformance/chat*.json.
struct ChatSummaryContractTests {
    private func vectors(_ file: String) throws -> [CJ] {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentContract/\(file).json")
        return try JSONDecoder().decode([CJ].self, from: Data(contentsOf: path))
    }

    @Test func pageShapesMatchSharedSchema() throws {
        let cases = try vectors("chat")
        #expect(cases.count >= 52)
        for row in cases {
            let name = try row.field("id")
            let page = try #require(row["page"])
            let expected = try #require(row["valid"]?.boolValue as Bool?)
            let valid = (try? NativePresentation.validate(page)) != nil
            #expect(valid == expected, "\(name)")
        }
    }

    @Test func packageAndPreviewMatchSharedCLI() throws {
        let cases = try vectors("chat-summary")
        #expect(cases.count >= 22)
        for row in cases {
            let name = try row.field("name")
            let package = try #require(row["files"]?.objectValue)
            let files = try package.mapValues { try JSONEncoder().encode($0) }
            let minimum = try #require(package["component.json"]?["minAidesVersion"]?.stringValue)
            let supported = try PackageContract.supports(minimum)
            let expected = try #require(row["valid"]?.boolValue as Bool?) && supported
            let preview = (try? ComponentMessages.preflight(files)) != nil
            let validated = try? PackageContract(files: files).validate()
            #expect(preview == expected, "preview: \(name)")
            #expect((validated != nil) == expected, "package: \(name)")
            if let (manifest, definitions) = validated {
                let requirements = InstalledComponent.hostRequirements(manifest, definitions: definitions)
                let hasChat = definitions.values.contains { $0["chat"] != nil }
                #expect((requirements["chatSummary"] == .int(1)) == hasChat, "\(name)")
                #expect(HostCapability.accepts(requirements, advertised: HostCapability.advertisement))
                #expect(HostCapability.accepts(requirements, advertised: HostCapability.capabilities(for: "0.8.2")) == !hasChat)
            }
        }
    }

    @Test func folderPreviewRejectsSpoofedMapDescriptors() throws {
        let rows = try vectors("chat-summary")
        let package = try #require(rows.first { $0["name"] == .string("apple-map-receipt") }?["files"]?.objectValue)
        let original = try #require(package["connector/local.json"]?.objectValue)
        let operation = try #require(original["operations"]?.arrayValue?.first?.objectValue)
        let execution = try #require(operation["execution"]?.objectValue)
        let mutations: [String:CJ] = ["capability": .string("service"), "adapter": .string("storage"),
                                      "version": .int(2), "action": .string("execute"),
                                      "profile": .object(["id": .string("apple.contacts")])]
        for (name, value) in mutations {
            var op = operation, descriptor = execution, body = original
            descriptor[name] = value
            op["execution"] = .object(descriptor)
            body["operations"] = .array([.object(op)])
            var files = try package.mapValues { try JSONEncoder().encode($0) }
            files["connector/local.json"] = try JSONEncoder().encode(CJ.object(body))
            #expect(throws: StorageError.self, "map descriptor: \(name)") {
                try ComponentMessages.preflight(files)
            }
        }
    }

    @Test func minimumAndPresentationCannotBeDowngraded() throws {
        let rows = try vectors("chat-summary")
        let package = try #require(rows.first { $0["name"] == .string("entry-only") }?["files"]?.objectValue)
        let original = try #require(package["component.json"]?.objectValue)
        let originalPage = try #require(package["views/panel.json"]?.objectValue)
        for version in ["0.8.2", "0.8.3-beta.1", "0.8.3", "0.8.3+test", "9999.0.0"] {
            for dialect in [1, 2, 3, 4] {
                var fields = original, page = originalPage
                fields["minAidesVersion"] = .string(version)
                page["presentationVersion"] = dialect == 1 ? nil : .int(dialect)
                var files = try package.mapValues { try JSONEncoder().encode($0) }
                files["component.json"] = try JSONEncoder().encode(CJ.object(fields))
                files["views/panel.json"] = try JSONEncoder().encode(CJ.object(page))
                let compatible = try PackageContract.supports(version)
                let valid = dialect >= 3 && compatible && ["0.8.3", "0.8.3+test"].contains(version)
                #expect(((try? ComponentMessages.preflight(files)) != nil) == valid, "\(version) v\(dialect)")
                #expect(((try? PackageContract(files: files).validate()) != nil) == valid, "\(version) v\(dialect)")
            }
        }
    }

    @Test func oldPageDialectsStillInstallWithoutSummaryDeclarations() throws {
        let manifest = #"""
        {"schemaVersion":1,"id":"legacy","name":"Legacy","version":"1.0.0","minAidesVersion":"0.6.0",
         "views":[{"id":"view","name":"View","entry":"views/view.json"}]}
        """#
        for version in [1,2] {
            var fields: [String:CJ] = ["title": .string("Legacy"), "layout": .array([.object(["type": .string("text")])])]
            if version == 2 { fields["presentationVersion"] = .int(2) }
            let page = CJ.object(fields)
            let files = ["component.json": Data(manifest.utf8), "views/view.json": try JSONEncoder().encode(page)]
            _ = try ComponentMessages.preflight(files)
            let (model, definitions) = try PackageContract(files: files).validate()
            #expect(definitions["views/view.json"] == page)
            #expect(InstalledComponent.hostRequirements(model, definitions: definitions) == .object([:]))
        }
    }

    @Test func archiveReviewChecksActualPageRequirementsAgainstBothPeers() throws {
        let rows = try vectors("chat-summary")
        for fixture in ["legacy-unchanged", "entry-only"] {
            let package = try #require(rows.first { $0["name"] == .string(fixture) }?["files"]?.objectValue)
            let files = try package.mapValues { try JSONEncoder().encode($0) }
            let manifest = try #require(package["component.json"])
            let minimum = try manifest.field("minAidesVersion")
            let batch = LocalImport(source: "fixture", files: files)
            let entry = CJ.object([
                "id": .string("demo"), "name": .string("Demo"), "description": .string(""),
                "version": .string("1.1.0"), "minAidesVersion": .string(minimum),
                "entries": .array([.object(["kind": .string("connector"), "id": .string("local")]),
                                    .object(["kind": .string("view"), "id": .string("panel")])]),
                "capabilities": .array([.object([
                    "connector": .string("local"), "operation": .string("list"), "adapter": .string("storage"),
                    "resources": .array([]), "effects": .array([.string("read")]),
                    "availability": .array([.string("view"), .string("agent")])
                ])])
            ])
            let supported = try PackageContract.supports(minimum)
            for peer in [CJ.null, HostCapability.capabilities(for: "0.8.2"), HostCapability.capabilities(for: "0.8.3")] {
                let compatible = supported && (fixture == "legacy-unchanged" || peer["chatSummary"] == .int(1))
                let verified = try? CatalogDeclarations.verify(entry, package: batch, advertised: peer)
                #expect((verified != nil) == compatible, "\(fixture)")
            }
        }
    }
}
