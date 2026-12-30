import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatRoutesTests {
    private let home = ChatRequest(id: UUID(), title: "Review", projectID: nil, areaID: nil)

    @Test(arguments: ["ordinary", "literal", "message", "selection", "upload", "sensitive", "credential"])
    func creationNeverCarriesAnUnsubmittedDraft(_ source: String) async throws {
        let draft = Chat(title: "", role: .task, projectID: UUID(), areaID: UUID())
        var selection: TurnSelection?
        var text = "Workshop DRIFT48\nAdditional private wording"
        switch source {
        case "message":
            selection = TurnSelection(revision: 1)
            selection?.messageOnly = true
        case "selection":
            selection = TurnSelection(revision: 2)
            selection?.selectedOnly = true
            selection?.documents = [UUID()]
        case "literal": text += "\nMedical record\n诊断：测试"
        case "sensitive": text += "\n身份证号 123456789012345678"
        case "credential": text += "\npassword: EXAMPLE-CODE"
        default: break
        }
        let request = ChatRequest.opening(text, in: draft, id: draft.id, selection: selection,
                                          attached: source == "upload")
        let encoded = try AppJSON.encoder().encode(request)
        let body = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(!String(decoding: encoded, as: UTF8.self).contains("DRIFT48"))
        #expect(body["automaticallyTitle"] as? Bool == (source == "ordinary" || source == "literal"))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("123456789012345678"))
        let title = try #require(body["title"] as? String)
        // Creating a chat and submitting its first turn are two writes.
        // This is the entire remote object if submission fails or is cancelled.
        let shell = Chat(title: title, role: .task, projectID: draft.projectID, areaID: draft.areaID,
                         id: draft.id, awaitsAutomaticTitle: request.automaticallyTitle ? true : nil)
        let id = try await ChatRoutes.chats.create(request, known: []) { _ in [shell] }
        #expect(id == draft.id && shell.title == L10n.text("New Chat") && shell.messages.isEmpty)
    }

    @Test(arguments: [true, false])
    func pathsAreChosenBeforePosting(syncAvailable: Bool) async throws {
        let routes = ChatRoutes(syncAvailable: syncAvailable)
        let root = syncAvailable ? "chats" : "threads"
        let id = try await routes.create(home, known: []) { path in
            #expect(path == [root])
            return [Chat(title: home.title, role: .task), Chat(title: home.title, role: .task, id: home.id)]
        }
        #expect(id == home.id)
        #expect(routes.path(.model, in: id) == [root, id.uuidString, "model"])
        #expect(routes.path(.archive, in: id) == [root, id.uuidString, "archive"])
        #expect(routes.path(.selected, in: id) == [root, id.uuidString, "selected-messages"])
        #expect(routes.path(.messageOnly, in: id) == [root, id.uuidString, "message-only"])
        #expect(routes.path(.messages, in: id) == [root, id.uuidString, "messages"])
        #expect(routes.path(.attachments, in: id) == [root, id.uuidString, "attachment-messages"])
    }

    @Test func onlyLegacyHomeAcceptsASingleNewServerAssignedID() async throws {
        let existing = Chat(title: home.title, role: .task)
        let created = Chat(title: home.title, role: .task)
        let area = Chat(title: home.title, role: .task, areaID: UUID())
        let test = [existing, area, created]
        let matched = try await ChatRoutes.threads.create(home, known: [existing.id]) { _ in test }
        #expect(matched == created.id)

        await #expect(throws: ServerError.self) {
            try await ChatRoutes.threads.create(home, known: []) { _ in test }
        }
        await #expect(throws: ServerError.self) {
            try await ChatRoutes.chats.create(home, known: [existing.id]) { _ in test }
        }
        let request = ChatRequest(id: UUID(), title: home.title, projectID: UUID(), areaID: area.areaID)
        await #expect(throws: ServerError.self) {
            try await ChatRoutes.threads.create(request, known: []) { path in
                #expect(path == ["chats"])
                return [Chat(title: home.title, role: .task, id: request.id)]
            }
        }
    }

    @Test(arguments: [true, false])
    func failedOrIndeterminateCreationNeverReplaysThePost(syncAvailable: Bool) async {
        let routes = ChatRoutes(syncAvailable: syncAvailable)
        for failure in [ServerError.invalidResponse, .response(status: 404, message: "Missing"),
                        .response(status: 500, message: "Unknown")] {
            var calls = 0
            await #expect(throws: ServerError.self) {
                try await routes.create(home, known: []) { _ in
                    calls += 1
                    throw failure
                }
            }
            #expect(calls == 1)
        }
    }
}
