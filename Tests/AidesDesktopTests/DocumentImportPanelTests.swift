import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DocumentImportPanelTests {
    typealias Value = ComponentJSON
    typealias Body = ComponentClient.Payload

    @Test func explicitSelectionFreezesOnlyTheChosenBytesAndNeverUploadsTheSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try LocalImport.makeDirectory(root)
        let file = root.appending(path: "Notes.md")
        let original = Data("Confirmed bytes".utf8)
        try original.write(to: file)
        #expect(throws: (any Error).self) { try LocalImport.documentSelection(at: file, protected: [root.path]) }
        let link = root.appending(path: "Link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: (any Error).self) { try LocalImport.documentSelection(at: link, protected: []) }
        let batch = try LocalImport.documentSelection(at: root, protected: [])
        try Data("Changed on disk".utf8).write(to: file)
        #expect(batch.files.count == 1)
        let workspace = Value.string(UUID().uuidString), area = UUID()
        let set = Value.object(["id": .string(UUID().uuidString), "area": .string(area.uuidString),
                                "documents": .bool(true), "revision": .number(5)])
        var sent = [Body]()
        let client = ComponentClient(area: area) { input in
            if input["action"] == .string("catalog") {
                return .object(["revision": .number(8), "installations": .array([]), "workspaceID": workspace,
                                "copyImportVersion": .number(1), "datasets": .array([set])])
            }
            sent.append(input)
            return .object(["workspaceID": workspace, "imported": .number(1)])
        }
        await client.refresh(force: true)
        let pin = try DocumentImportTarget(client: client, target: set, library: false, revision: 8)
        try await pin.send(batch, client: client)
        let input = try #require(sent.first)
        #expect(input["action"] == .string("importDocuments") && input["workspaceID"] == workspace)
        #expect(input["dataset"] == set["id"] && input["version"] == .number(5) && input["revision"] == .number(8))
        #expect(input["files"] == .array([.object(["name": .string("Notes.md"), "digest": .string(LocalImport.digest(original)),
            "content": .string(original.base64EncodedString())])]))
        let text = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        #expect(!text.contains(root.lastPathComponent) && !text.contains(batch.source))
        client.invalidate()
        await client.refresh(force: true)
        await #expect(throws: (any Error).self) { try await pin.send(batch, client: client) }
        #expect(sent.count == 1)
    }

    @Test func legacyLibraryPinAndOldHostCapabilities() async throws {
        let area = UUID(), packageID = Value.string(UUID().uuidString), generation = Value.string(UUID().uuidString)
        let workspace = Value.string(UUID().uuidString)
        let binding = Value.object(["id": .string(UUID().uuidString), "area": .string(area.uuidString),
            "installation": packageID, "entry": .string("documents"), "enabled": .bool(true), "version": .number(3)])
        let batch = LocalImport(source: "never-sent", files: ["One.md": Data("One".utf8)])
        for old in [true, false] {
            var sent = [Body]()
            let client = ComponentClient(area: area) { input in
                if input["action"] == .string("catalog") {
                    var body: Body = ["revision": .number(8), "workspaceID": workspace, "bindings": .array([binding]),
                        "installations": .array([.object(["id": packageID, "generation": generation])])]
                    if !old { body["copyImportVersion"] = .number(1) }
                    return .object(body)
                }
                sent.append(input)
                return .object(["workspaceID": workspace, "imported": .number(1)])
            }
            await client.refresh(force: true)
            let target = try DocumentImportTarget(client: client, target: binding, library: true, revision: 8)
            if old {
                await #expect(throws: (any Error).self) { try await target.send(batch, client: client) }
                #expect(sent.isEmpty)
            } else {
                try await target.send(batch, client: client)
                let input = try #require(sent.first)
                #expect(input["binding"] == binding["id"] && input["installation"] == packageID && input["generation"] == generation)
                #expect(input["dataset"] == nil && input["version"] == .number(3))
            }
            _ = try await client.requestData("shares", ["area": .string(area.uuidString)])
            #expect(sent.last?["workspaceID"] == (old ? nil : workspace))
        }
    }

    @Test func staleDeniedAndOversizeImportsGiveDistinctLocalGuidance() async throws {
        let area = UUID(), workspace = Value.string(UUID().uuidString)
        let set = Value.object(["id": .string(UUID().uuidString), "area": .string(area.uuidString),
                                "documents": .bool(true), "revision": .number(1)])
        let batch = LocalImport(source: "local", files: ["One.md": Data("One".utf8)])
        for (status, message) in [(403, "This collection or library is no longer available for import."),
                                  (409, "Reload before saving."), (413, "Select a smaller folder.")] {
            let client = ComponentClient(area: area) { input in
                if input["action"] == .string("catalog") {
                    return .object(["revision": .number(2), "installations": .array([]), "workspaceID": workspace,
                                    "copyImportVersion": .number(1), "datasets": .array([set])])
                }
                throw ServerError.response(status: status, message: "Server message")
            }
            await client.refresh(force: true)
            let pin = try DocumentImportTarget(client: client, target: set, library: false, revision: 2)
            do {
                try await pin.send(batch, client: client)
                Issue.record("Unexpectedly imported a rejected document")
            } catch {
                #expect(error.localizedDescription == message)
                #expect(L10n.error(message, language: .simplifiedChinese) != message)
            }
        }
    }
}
