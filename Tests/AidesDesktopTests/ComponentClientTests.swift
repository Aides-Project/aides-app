import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentClientTests {
    @Test func staleResultCannotRepopulateWidgetAfterRevocation() async throws {
        let area = UUID()
        let binding = ComponentJSON.object(["id": .string(UUID().uuidString), "version": .number(1),
             "area": .string(area.uuidString), "enabled": .bool(true)])
        var revision = 0
        var continuation: CheckedContinuation<ComponentJSON, Never>?
        var catalogs = 0
        let client = ComponentClient(area: area) { payload in
            switch payload["action"] {
            case .string("invoke"): return await withCheckedContinuation { continuation = $0 }
            case .string("revision"): return .object(["revision": .number(Double(revision))])
            default:
                catalogs += 1
                return .object(["revision": .number(Double(revision)), "installations": .array([]),
                                "bindings": .array(revision == 0 ? [binding] : [])])
            }
        }
        await client.refresh()
        await client.refresh()
        #expect(catalogs == 1)
        let task = Task { try? await client.pageRequest("invoke", binding: binding) }
        while continuation == nil { await Task.yield() }
        revision += 1
        await client.refresh()
        #expect(catalogs == 2)
        #expect(client.bindings.isEmpty)
        continuation?.resume(returning: .string("private data"))
        let value = await task.value
        #expect(value == nil)
        let denied = try? await client.pageRequest("invoke", binding: binding)
        #expect(denied == nil)
    }

    @Test func clientProjectsOnlyAreaAndProjectBindings() async {
        let area = UUID(), project = UUID()
        let allowed = ComponentJSON.object(["id": .string("valid"), "area": .string(area.uuidString),
            "projects": .array([.string(project.uuidString)])])
        let rows = [allowed, allowed.updating("area", .string(UUID().uuidString)),
                    allowed.updating("projects", .array([.string(UUID().uuidString)]))]
        let client = ComponentClient(area: area, project: project) { _ in
            .object(["revision": .number(9), "installations": .array([]), "bindings": .array(rows)])
        }
        await client.refresh()
        #expect(client.bindings == [allowed])
        client.invalidate()
        #expect(client.catalog == nil)
        #expect(client.bindings.isEmpty)
    }

    @Test func calendarMovesKeepRevisionAndRowVersionAndProposalsStayExplicit() throws {
        let input = ComponentJSON.object(["revision": .string("$data.events.revision"),
            "records": .array([.object(["id": .string("$row.id"), "version": .string("$row.version"), "date": .string("$row.date")])])])
        let row = ComponentJSON.object(["id": .string("one"), "version": .number(4), "date": .string("2026-05-01")])
        let request = try ComponentPage.parameters(.object(["input": input]), state: .null, row: row,
            data: ["events": .object(["revision": .number(22)])])
        #expect(request.items("records") == [row])
        #expect(request["revision"] == .number(22))
        let apply = ComponentJSON.object(["input": .object(["records": .string("$result.records")])])
        #expect(throws: ComponentPage.Invalid.self) { try ComponentPage.parameters(apply, state: .null, row: .null) }
        let submitted = try ComponentPage.parameters(apply, state: .null, row: .null, result: request)
        #expect(submitted.items("records") == [row])
    }
}

extension ComponentClientTests {
    @Test func newBindingsAreOptInAndCannotUseSameIDForkOrOtherArea() {
        let area = UUID()
        let entry = ComponentJSON.object(["id": .string("view"), "requires": .array([.string("connector:bank")])])
        let draft = BindingDraft(area: area, installation: "one", kind: "view", entry: entry)
        #expect(draft.value["id"] == nil)
        #expect(!draft.value.flag("eligible"))
        #expect(draft.value.items("operations").isEmpty)
        let skill = BindingDraft(area: area, installation: "one", kind: "skill", entry: entry)
        #expect(skill.value.flag("manual"))
        let binding = ComponentJSON.object(["kind": .string("connector"), "entry": .string("bank"),
            "installation": .string("one"), "area": .string(area.uuidString), "enabled": .bool(true)])
        let list = [binding, binding.updating("area", .string(UUID().uuidString)),
                    binding.updating("installation", .string("fork")), binding.updating("enabled", .bool(false)),
                    binding.updating("entry", .string("other"))]
        #expect(draft.candidates(for: entry, in: list) == [binding])
    }

    @Test func staleEditsAndFailedPostsNeverRetry() async throws {
        var posts = 0
        let client = ComponentClient(area: nil) { payload in
            if payload["action"] == .string("catalog") {
                return .object(["revision": .number(2), "installations": .array([])])
            }
            posts += 1
            throw ServerError.invalidResponse
        }
        await client.refresh()
        try? await client.change("bind", [:], at: 1)
        #expect(posts == 0)
        try? await client.change("bind", [:], at: 2)
        #expect(posts == 1)
    }
}

extension ComponentClientTests {
    @Test func staleLeaseIsHiddenEvenWithoutAnIncrementalCommit() async {
        let area = UUID()
        let client = ComponentClient(area: area) { _ in
            .object(["revision": .number(1), "installations": .array([]), "bindings": .array([
                .object(["id": .string("sample"), "area": .string(area.uuidString), "enabled": .bool(true),
                         "expires": .number(1)])
            ])])
        }
        await client.refresh()
        #expect(client.catalog == nil)
        #expect(client.bindings.isEmpty)
    }
}
