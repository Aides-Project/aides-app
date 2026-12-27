import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ProjectEditFolderPickerTests {
    @Test(arguments: ProjectEditMode.allCases)
    func editPromptIsForTheCorrectHostRevisionAndScope(_ mode: ProjectEditMode) throws {
        let host = UUID(), requester = UUID(), request = UUID()
        let access = ProjectEditAccess(mode: mode, recursive: true, exclusions: ["samples/private"])
        let scope = ResourceScope(target: host, project: UUID(), area: UUID(), previous: UUID(), access: access)
        let pending = scope.fields.updating("id", .string(request.uuidString))
            .updating("requester", .string(requester.uuidString)).updating("status", .string("pending"))
        let prompt = try #require(ResourcePrompt(pending, host: host))
        #expect(prompt.folder && scope.folder && !prompt.metric)
        #expect(try ProjectEditAccess.selection(prompt.row["access"]) == access)
        #expect(ResourcePrompt(pending, host: requester) == nil)
        #expect(ResourcePrompt(pending.updating("access", nil), host: host) == nil)
        #expect(ResourcePrompt(pending.updating("reuse", .string(UUID().uuidString)), host: host) == nil)
        let ready = pending.updating("status", .string("ready")).updating("name", .string("Writing"))
        #expect(try ReadyResource(ready, scope: scope, requester: requester, expected: request).name == "Writing")
        for key in ["access", "previous", "target", "project", "area", "requester", "purpose", "id", "reuse"] {
            let value = ready.updating(key, .string(UUID().uuidString))
            #expect(throws: (any Error).self) {
                try ReadyResource(value, scope: scope, requester: requester, expected: request)
            }
        }

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let pin = try ComponentFilePin.choose(root, directory: true)
        let file = try prompt.stage(root, ticket: UUID(), root: root.appending(path: "context"))
        let ticket = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: file))
        #expect(ticket["parent"] == pin.identity && ticket["request"] == request.uuidString)
        #expect(ticket["issued"] != nil && ticket["version"] == nil)
        #expect(!String(decoding: try JSONEncoder().encode(scope.request("start")), as: UTF8.self)
            .contains(root.lastPathComponent))
    }
}
