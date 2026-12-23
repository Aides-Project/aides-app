import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentClientTests {
    @Test func changedSessionClearsCatalogAndOffersLocalizedRecovery() async {
        let client = ComponentClient(area: UUID()) { payload in
            if payload["action"] == .string("revision") { throw CancellationError() }
            return .object(["revision": .number(1), "installations": .array([.object(["id": .string("fixture")])])])
        }
        await client.refresh()
        #expect(client.installations.count == 1)
        let initial = client.epoch
        await client.refresh()
        #expect(client.epoch != initial && client.catalog == nil)
        #expect(client.message == L10n.text("Reconnect in Settings → Server to manage components."))
        await client.refresh()
        #expect(client.message == nil && client.installations.count == 1)
    }

    @Test func staleResultCannotRepopulateWidgetAfterRevocation() async throws {
        let area = UUID()
        let binding = ComponentJSON.object(["id": .string(UUID().uuidString), "version": .number(1),
             "area": .string(area.uuidString), "enabled": .bool(true)])
        @MainActor final class Stamp { var revision = 0 }
        let stamp = Stamp()
        var continuation: CheckedContinuation<ComponentJSON, Never>?
        var catalogs = 0
        let client = ComponentClient(area: area) { payload in
            switch payload["action"] {
            case .string("invoke"): return await withCheckedContinuation { continuation = $0 }
            case .string("revision"): return .object(["revision": .number(Double(stamp.revision))])
            default:
                catalogs += 1
                return .object(["revision": .number(Double(stamp.revision)), "installations": .array([]),
                                "bindings": .array(stamp.revision == 0 ? [binding] : [])])
            }
        }
        await client.refresh()
        await client.refresh()
        #expect(catalogs == 1)
        let task = Task { try? await client.pageRequest("invoke", binding: binding) }
        while continuation == nil { await Task.yield() }
        stamp.revision += 1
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
        _ = try? await client.change("bind", [:], at: 1)
        #expect(posts == 0)
        _ = try? await client.change("bind", [:], at: 2)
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

extension ComponentClientTests {
    @Test func stalePageNeverLoadsOrDisplaysTheReplacementAccount() async throws {
        let area = UUID()
        let connector = ComponentJSON.object(["id": .string("repository"), "kind": .string("connector"),
            "area": .string(area.uuidString), "entry": .string("repository"), "installation": .string("app"),
            "enabled": .bool(true), "version": .number(2), "connection": .string("a"),
            "resources": .array([.string("team/demo")])])
        let page = ComponentJSON.object(["id": .string("pulls"), "name": .string("Pull requests"),
            "area": .string(area.uuidString), "installation": .string("app"), "kind": .string("view"),
            "enabled": .bool(true), "version": .number(1), "connector": .string("repository"),
            "connectorVersion": .number(2), "configuration": .object(["resource": .string("team/demo")])])
        var current = connector
        var loads = 0
        let client = ComponentClient(area: area) { payload in
            if payload["action"] == .string("page") { loads += 1; return .object([:]) }
            return .object(["revision": current["version"] ?? .null, "installations": .array([]),
                "bindings": .array([current, page]), "connections": .array([
                    .object(["id": .string("a"), "entry": .string("repository"), "installation": .string("app"),
                             "name": .string("Work")]),
                    .object(["id": .string("b"), "entry": .string("repository"), "installation": .string("app"),
                             "name": .string("Personal")])
                ])])
        }
        await client.refresh()
        let display = client.pagePresentation(page)
        #expect(!display.needsReview && display.label.contains("Work") && display.label.contains("team/demo"))
        _ = try await client.pageRequest("page", binding: page)
        current = current.updating("version", .number(3)).updating("connection", .string("b"))
        await client.refresh(force: true)
        let stale = client.pagePresentation(page)
        #expect(stale.needsReview && !stale.label.contains("Personal") && !stale.label.contains("team/demo"))
        await #expect(throws: ComponentPagePresentation.ReviewRequired.self) {
            try await client.pageRequest("page", binding: page)
        }
        #expect(loads == 1)
        let updated = page.updating("connectorVersion", .number(3))
        #expect(client.pagePresentation(updated).label.contains("Personal"))
    }

    @Test func ledgerLabelsIdentifyEachDatasetAndExcludeOtherProjects() async {
        let area = UUID()
        let entry = ComponentJSON.object(["id": .string("ledger"), "requires": .array([.string("connector:ledger")])])
        let draft = BindingDraft(area: area, installation: "app", kind: "view", entry: entry)
        let first = ComponentJSON.object(["id": .string("one"), "name": .string("Ledger"), "version": .number(2),
            "kind": .string("connector"), "area": .string(area.uuidString), "entry": .string("ledger"),
            "installation": .string("app"), "enabled": .bool(true), "dataset": .string("dataset1")])
        let second = first.updating("id", .string("two")).updating("dataset", .string("dataset2"))
        let bindings = [first, second, first.updating("projects", .array([.string(UUID().uuidString)]))]
        #expect(draft.candidates(for: entry, in: bindings) == [first, second])
        let client = ComponentClient(area: area) { _ in
            .object(["revision": .number(1), "installations": .array([]), "bindings": .array(bindings),
                     "datasets": .array([
                        .object(["id": .string("dataset1"), "area": .string(area.uuidString), "name": .string("Travel")]),
                        .object(["id": .string("dataset2"), "area": .string(area.uuidString), "name": .string("Household")])
                     ])])
        }
        await client.refresh()
        let page = draft.value.updating("connectorVersion", .number(2))
        #expect(client.pagePresentation(page.updating("connector", .string("one"))).label.contains("Travel"))
        #expect(client.pagePresentation(page.updating("connector", .string("two"))).label.contains("Household"))
    }
}
