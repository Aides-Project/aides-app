import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AreaCollectionTests {
    @Test func nameAppearsOnlyOnRequestAndClearsOnlyOnCancelOrMatchingSave() {
        var draft = AreaCollectionDraft()
        #expect(!draft.isEditing && draft.title == nil)
        draft.begin()
        #expect(draft.isEditing && draft.title == nil)
        draft.name = "  \n"
        #expect(draft.title == nil)
        draft.name = String(repeating: "文", count: 121)
        #expect(draft.tooLong && draft.title == nil)
        draft.name = String(repeating: "👩‍💻", count: 60)
        #expect(draft.tooLong && draft.title == nil)
        draft.name = "  中文  "
        #expect(draft.title == "中文")
        draft.created("Older response")
        #expect(draft.name == "  中文  " && draft.isEditing)
        draft.created("中文")
        #expect(!draft.isEditing && draft.name.isEmpty)
        draft.begin()
        draft.name = "New draft"
        draft.cancel()
        #expect(!draft.isEditing && draft.name.isEmpty)
    }

    @MainActor @Test func listDisambiguatesNamesAndScopesCopiesAndMissingManagers() async throws {
        let area = UUID()
        let docs = ComponentJSON.object(["id": .string("11111111-1"), "area": .string(area.uuidString),
                                         "documents": .bool(true), "name": .string("Calendar")])
        let paused = docs.updating("id", .string("11111111-2")).updating("quarantined", .bool(true))
        let other = docs.updating("area", .string(UUID().uuidString)).updating("id", .string("other"))
        let records = docs.updating("id", .string("33333333-1")).updating("name", .string("Notes"))
            .updating("documents", .bool(false)).updating("manager", .string("missing"))
        let copies: [ComponentJSON] = [docs, paused, other, records].map {
            .object(["id": .string(UUID().uuidString), "binding": $0["id"] ?? .null])
        }
        let catalog = ComponentJSON.object(["revision": .number(1), "installations": .array([]),
            "datasets": .array([other, records, paused, docs]), "copies": .array(copies)])
        let client = ComponentClient(area: area) { _ in catalog }
        await client.refresh()
        let rows = AreaCollection.list(client)
        #expect(rows.map(\.title) == ["Calendar (11111111-1)", "Calendar (11111111-2)", "Notes"])
        #expect(rows.flatMap(\.copies) == [copies[0]])
        #expect(rows.last?.manager == nil)
        let pausedRow = rows.first { $0.paused }
        let hidden = try #require(pausedRow)
        #expect(hidden.managers(in: [docs]).isEmpty)
        let project = ComponentClient(area: area, project: UUID()) { _ in catalog }
        await project.refresh()
        #expect(AreaCollection.list(project).isEmpty)
    }

    @MainActor @Test func currentManagerIsNamedOnlyWhenNeededAndMembershipIsNeverInferred() async throws {
        let area = UUID()
        let row = ComponentJSON.object(["id": .string("events"), "name": .string("Calendar"),
                                        "manager": .string("package"), "area": .string(area.uuidString)])
        let manager = ComponentJSON.object(["id": .string("package"), "manifest": .object(["name": .string("Calendar")])])
        let workspace = UUID().uuidString
        let client = ComponentClient(area: area) { _ in
            .object(["revision": .number(1), "memberships": .bool(true), "workspaceID": .string(workspace),
                     "installations": .array([manager]), "datasets": .array([row])])
        }
        await client.refresh()
        let inactive = try #require(AreaCollection.list(client).first)
        let notice = try #require(inactive.managerNotice(in: client))
        #expect(!notice.contains("Calendar"))
        let joined = manager.updating("memberAreas", .array([.string(area.uuidString)]))
        let normal = AreaCollection(dataset: row, title: "Calendar", manager: joined, copies: [])
        #expect(normal.managerNotice(in: client) == nil)
        let linked = row.updating("sourceBound", .bool(true)).updating("name", .string("Work"))
        let restricted = AreaCollection(dataset: linked, title: "Work", manager: joined, copies: [])
        #expect(restricted.managerNotice(in: client)?.contains("Calendar") == true)
        #expect(!restricted.canOpen && restricted.managers(in: [manager]).isEmpty)
    }

    @Test func changeManagerKeepsCompatibleTargetsAndAdjacentMigrations() {
        let source = ComponentJSON.object(["id": .string("events"), "version": .number(1)])
        let next = source.updating("version", .number(2)).updating("migration",
            .object(["from": .number(1), "changes": .array([.object([:])])]))
        let set = ComponentJSON.object(["definition": source, "manager": .string("current")])
        let row = AreaCollection(dataset: set, title: "Events", manager: nil, copies: [])
        func package(_ name: String, _ schema: ComponentJSON) -> ComponentJSON {
            .object(["id": .string(name), "manifest": .object(["name": .string(name)]),
                     "connectors": .object(["entry": .object(["datasets": .array([schema])])])])
        }
        let options = [package("current", source), package("same", source), package("upgrade", next),
                       package("wrong", next.updating("id", .string("other"))),
                       package("invalid", source).updating("invalid", .bool(true))]
        #expect(row.managers(in: options).map(\.fieldID) == ["same", "upgrade"])
        let documents = AreaCollection(dataset: set.updating("documents", .bool(true)),
                                       title: "Copies", manager: nil, copies: [])
        let library = ComponentJSON.object(["id": .string("library"), "connectors": .object([
            "entry": .object(["resources": .array([.object(["type": .string("documents")])])])])])
        #expect(documents.managers(in: options + [library]) == [library])
    }
}

extension AreaCollectionTests {
    @MainActor @Test func lostCreateReplyReconcilesTheScopedListWithoutRepeatingTheChange() async throws {
        let area = UUID(), workspace = UUID(), id = UUID()
        var writes = 0
        let client = ComponentClient(area: area) { request in
            if request["action"] == .string("createCollection") {
                #expect(request["workspaceID"] == .string(workspace.uuidString))
                #expect(request["area"] == .string(area.uuidString))
                #expect(request["revision"] == .number(1))
                writes += 1
                throw URLError(.networkConnectionLost)
            }
            #expect(request["action"] == .string("catalog"))
            let dataset = ComponentJSON.object(["id": .string(id.uuidString), "area": .string(area.uuidString),
                "name": .string("Notes"), "documents": .bool(true)])
            return .object(["revision": .number(writes == 0 ? 1 : 2), "copyImportVersion": .number(1),
                "installations": .array([]), "workspaceID": .string(workspace.uuidString),
                "datasets": .array(writes == 0 ? [] : [dataset]), "copies": .array([])])
        }
        await client.refresh()
        do {
            try await client.changeData("createCollection", ["name": .string("Notes")], at: 1)
            Issue.record("A missing reply is not a confirmed save")
        } catch let error as StorageError {
            #expect(error.localizedDescription.contains("\n"))
        }
        #expect(writes == 1 && client.revision == 2)
        #expect(AreaCollection.list(client).map(\.id) == [id.uuidString])
    }
}
