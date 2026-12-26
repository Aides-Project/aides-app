import AidesCore
import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import AidesDesktop

struct AreaDataSettingsTests {
    typealias Value = ComponentJSON

    @Test func reviewFreezesBytesAndRejectsCorruptOrMalformedBackups() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try LocalImport.makeDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "sample.json")
        let bytes = Data("An isolated test document".utf8)
        let copy = Value.object(["name": .string("notes.txt"), "content": .string(bytes.base64EncodedString()),
                                 "digest": .string(LocalImport.digest(bytes))])
        let value = Value.object(["name": .string("Sample"), "definition": .object(["id": .string("documents")]),
                                  "records": .object([:]), "attachments": .array([copy])])
        try JSONEncoder().encode(value).write(to: file)
        let frozen = try AreaRestoreSnapshot.read(file, protected: [])
        #expect(throws: (any Error).self) { try AreaRestoreSnapshot.read(file, protected: [directory.path]) }
        try Data("{}".utf8).write(to: file)
        #expect(frozen.copies == 1 && frozen.records == 0 && frozen.data == value)
        #expect(throws: (any Error).self) { try AreaRestoreSnapshot.read(file, protected: []) }
        #expect(throws: (any Error).self) {
            try AreaRestoreSnapshot(value.updating("attachments", .array([copy.updating("digest", .string("wrong"))])))
        }
        #expect(throws: (any Error).self) { try AreaRestoreSnapshot(value.updating("records", .object(["bad": .number(1)]))) }
        let dataset = value.updating("attachments", nil).updating("records", .object(["sample": .array([.object([:])])]))
        #expect(try AreaRestoreSnapshot(dataset).records == 1)
    }

    @Test func exportsKeepFormatsAndDoNotOverwriteCopies() throws {
        let csv = "title\n日历\n"
        #expect(try AreaDatasetFormat.csv.encode(.string(csv)) == Data(csv.utf8))
        let record = Value.object(["name": .string("Sample")])
        let data = try AreaDatasetFormat.json.encode(record)
        #expect(try JSONDecoder().decode(Value.self, from: data) == record)
        #expect(throws: (any Error).self) { try AreaDatasetFormat.csv.encode(record) }
        #expect(throws: (any Error).self) { try AreaDatasetFormat.json.encode(.string(csv)) }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let reply = Value.object(["content": .string(data.base64EncodedString())])
        let row = Value.object(["digest": .string(LocalImport.digest(data))])
        let verified = try AreaCopyExport.verifiedBytes(reply, for: row)
        #expect(throws: (any Error).self) { try AreaCopyExport.verifiedBytes(reply, for: .object([:])) }
        try AreaCopyExport.write(verified, to: url)
        #expect(throws: (any Error).self) { try AreaCopyExport.write(Data(), to: url) }
        #expect(try Data(contentsOf: url) == data)
    }

    @MainActor @Test func staleAreaOrLeaseCannotConfirmAnOldReview() async throws {
        let workspace = Workspace(preview: true)
        let client = ComponentClient(area: UUID()) { _ in
            .object(["revision": .number(2), "installations": .array([])])
        }
        await client.refresh(force: true)
        let pin = try #require(AreaDataScope(workspace, client: client, revision: 2))
        try pin.check(workspace, client: client)
        #expect(AreaDataScope(workspace, client: client, revision: 3) == nil)
        client.invalidate()
        await client.refresh(force: true)
        #expect(throws: (any Error).self) { try pin.check(workspace, client: client) }
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func systemPanelsAreSingleSelectionAndFormatSpecific() {
        let backup = AreaDatasetFormat.restorePanel()
        #expect(backup.allowedContentTypes == [.json] && !backup.allowsMultipleSelection)
        #expect(!backup.canChooseDirectories && !backup.resolvesAliases)
        let folder = AreaImportPanelFactory.importPanel(library: true)
        #expect(folder.canChooseDirectories && !folder.canChooseFiles && !folder.resolvesAliases)
        let file = AreaImportPanelFactory.importPanel(library: false)
        #expect(file.canChooseDirectories && file.canChooseFiles && !file.allowsMultipleSelection)
        #expect(file.allowedContentTypes.contains(.pdf))
        for format in [AreaDatasetFormat.json, .csv] {
            let panel = format.exportPanel(dataset: .object(["id": .string("example")]))
            #expect(panel.allowedContentTypes == [format.type])
            #expect(panel.nameFieldStringValue.hasSuffix("." + format.rawValue))
        }
    }
}
