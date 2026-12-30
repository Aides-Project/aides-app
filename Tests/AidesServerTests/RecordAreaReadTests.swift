import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RecordAreaReadTests {
    private struct Fixture {
        let workspace = UUID()
        let travel = Area(name: "旅行", icon: .book, sortOrder: 0)
        let work = Area(name: "工作", icon: .book, sortOrder: 1)
        let peer = PairedDevice(name: "Synthetic peer")
        let draft: OptionsRequest
        let gateway = OperationGateway(registry: ComponentRegistry(workspace:
            FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        var state = ServerState()

        init() {
            state.workspaceID = workspace
            state.app.devices = [peer]
            state.app.areas = [travel, work]
            let chat = Chat(title: "Origin", role: .task, areaID: travel.id)
            state.app.chats = [chat]
            draft = OptionsRequest(chat)
        }

        var caller: WorkspaceCaller { .page(device: peer.id, draft: draft) }

        // Simulate a locator already issued by a host before literal-only
        // search. Reopening still checks its signature and each exact row.
        func previousTotal(_ data: ComponentDataset, ranges: String, visible: [CJ]) throws -> WorkspaceSource {
            let locator = try RecordDatasetSearch(data.id, in: state)
            let position = "sum:0:" + ranges
            let stamp = try TaskBasis.fingerprint([locator.stamp, position, TaskBasis.fingerprint(visible)])
            let source = WorkspaceSource(workspace: workspace, area: data.area, kind: .record, id: data.id,
                version: data.revision, position: position, fingerprint: stamp, binding: nil, generation: nil, localOnly: true)
            return try WorkspaceSourceAuth(state).issue(source)
        }

        func search(_ query: String, area: UUID? = nil, kind: WorkspaceSourceKind = .record,
                    limit: Int = 20, cursor: String? = nil) async throws -> WorkspaceSearchPage {
            let input = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: query,
                area: area, kind: kind, cursor: cursor, limit: limit)
            return try await gateway.searchWorkspace(input, caller: caller, in: state)
        }

        func data(_ name: String, collection: String, fields: [String], area: UUID,
                  rows: [CJ]) -> ComponentDataset {
            var properties = [String: CJ]()
            for field in fields + ["id"] { properties[field] = .object(["type": .string("string")]) }
            if fields.contains("amount") {
                properties["amount"] = .object(["type": .string("string"), "format": .string("decimal")])
            }
            let schema = CJ.object(["type": .string("object"), "properties": .object(properties)])
            let descriptor = CJ.object(["id": .string(collection), "schema": schema])
            let spec = CJ.object(["id": .string(name), "collections": .array([descriptor])])
            var data = ComponentDataset(area: area, name: name, definition: spec, revision: 8)
            data.records[collection] = rows
            return data
        }
    }

    @Test func retainedCalendarIsReadOnlyAcrossAreasAndChecksExactReferences() async throws {
        var f = Fixture()
        let event = CJ.object(["id": .string("opaque-row"), "title": .string("项目例会"), "version": .int(3),
                               "date": .string("2033-05-06"), "time": .string("14:00"), "timeZone": .string("UTC")])
        for area in [f.travel.id, f.work.id] {
            let calendar = f.data("calendar", collection: "events", fields: ["title","date","time","timeZone"],
                                  area: area, rows: [event])
            f.state.components.datasets[calendar.id] = calendar
        }
        let page = try await f.search("例会", limit: 1)
        #expect(page.total == 2)
        #expect(page.hits.first?.source.area == f.travel.id)
        let cursor = try #require(page.nextCursor)
        let next = try await f.search("例会", limit: 1, cursor: cursor)
        let source = try #require(next.hits.first?.source)
        #expect(source.area == f.work.id)
        #expect(source.binding == nil && source.localOnly && source.version == 8)
        let adapter = RecordWorkspaceAdapter()
        let frozen = try adapter.freeze(in: f.state)
        #expect(adapter.allows(source, frozen: frozen, in: f.state))
        #expect(try RecordWorkspaceAdapter.calendarEvent(source, in: f.state) == event)
        let read = try await f.gateway.readWorkspace(source, caller: f.caller, in: f.state)
        #expect(read.contains("14:00") && !read.contains("opaque-row"))
        let stored = String(decoding: try AppJSON.encoder().encode(source), as: UTF8.self)
        #expect(!stored.contains("例会") && !stored.contains("opaque-row"))
        #expect(f.state.components.shares == nil && f.state.components.datasets[source.id]?.manager == nil)
        #expect(f.state.components.datasets[source.id]?.records["events"] == [event])
        #expect(throws: (any Error).self) { try f.state.validateWorkspaceSource(source.unsigned) }
        let filtered = try await f.search("例会", area: f.work.id)
        #expect(filtered.hits.map(\.source) == [source])
        for weekday in ["周五", "Friday"] {
            let day = try await f.search(weekday, area: f.work.id)
            #expect(day.hits.isEmpty)
        }
        let dated = try await f.search("2033-05-06", area: f.work.id)
        #expect(dated.hits.map(\.source) == [source])
        let unrelated = try await f.search("星期四")
        #expect(unrelated.total == 0)

        var revoked = f.state
        revoked.app.devices = []
        await #expect(throws: (any Error).self) {
            _ = try await f.gateway.readWorkspace(source, caller: f.caller, in: revoked)
        }
        var changed = f.state
        changed.components.datasets[source.id]?.records["events"] = [.object(["id": .string("new"), "title": .string("例会")])]
        #expect(throws: (any Error).self) { try changed.validateWorkspaceSource(source) }
        f.state.components.datasets[source.id]?.revision += 1
        #expect(!adapter.allows(source, frozen: frozen, in: f.state))
        #expect(throws: (any Error).self) { try f.state.validateWorkspaceSource(source) }
        let fresh = try await f.search("例会", area: f.work.id)
        let replacement = try #require(fresh.hits.first?.source)
        #expect(!adapter.allows(replacement, frozen: frozen, in: f.state))
        f.state.workspaceID = UUID()
        #expect(throws: (any Error).self) { try f.state.validateWorkspaceSource(replacement) }
    }

    @Test func aggregateOnlyUsesProjectedRowsAndRechecksEveryContributor() async throws {
        var f = Fixture()
        func row(_ id: String, _ label: String, _ amount: String) -> CJ {
            .object(["id": .string(id), "description": .string(label), "amount": .string(amount),
                     "undeclared": .string("invisible"), "path": .string("/private/synthetic"),
                     "password": .string("never-search-this")])
        }
        let data = f.data("ledger", collection: "records", fields: ["description","amount","path","password"],
            area: f.work.id, rows: [row("a","差旅报销 A","1.25"), row("b","其他项目","100"),
                                   row("c","差旅报销 B","2.30"), row("d","差旅报销 密码: synthetic","90")])
        f.state.components.datasets[data.id] = data
        for hidden in ["synthetic", "invisible", "never-search-this"] {
            let page = try await f.search(hidden)
            #expect(page.total == 0)
        }
        let items = try await f.search("差旅")
        #expect(items.total == 2)
        let totals = try await f.search("差旅报销合计")
        #expect(totals.hits.isEmpty)
        let visible = [("a", "差旅报销 A", "1.25"), ("c", "差旅报销 B", "2.30")].map { entry in
            CJ.object(["id": .string(entry.0), "description": .string(entry.1), "amount": .string(entry.2)])
        }
        let total = try f.previousTotal(data, ranges: "0-1,2-3", visible: visible)
        let result = try await f.gateway.readWorkspace(total, caller: f.caller, in: f.state)
        #expect(result.contains("3.55 (2)") && !result.contains("差旅"))
        #expect(throws: (any Error).self) { try RecordWorkspaceAdapter.calendarEvent(total, in: f.state) }
        f.state.components.datasets[data.id]?.records["records"]?[2] = row("c", "差旅报销 B", "4.80")
        #expect(throws: (any Error).self) { try f.state.validateWorkspaceSource(total) }
    }

    @Test func aggregateSpansMultiplePagesAndReportsExactDecimalSum() async throws {
        var f = Fixture()
        let rows = (0..<501).map { index in
            CJ.object(["id": .string("r\(index)"), "amount": .string("0.10"), "title": .string("Taxi")])
        }
        let data = f.data("ledger", collection: "records", fields: ["title","amount"], area: f.work.id, rows: rows)
        f.state.components.datasets[data.id] = data
        let page = try await f.search("total for taxi")
        #expect(page.hits.isEmpty)
        let literal = try await f.search("taxi")
        #expect(literal.total == 501 && literal.hits.allSatisfy { $0.source.position.hasPrefix("row:") })
        let total = try f.previousTotal(data, ranges: "0-501", visible: rows)
        let body = try await f.gateway.readWorkspace(total, caller: f.caller, in: f.state)
        #expect(body.contains("50.1 (501)"))
    }

    @Test func amountsAndWeekdayNamesStayLiteralInRecordSearch() async throws {
        var f = Fixture()
        let names = ["sum", "Total for Taxi", "差旅报销合计", "总计", "总金额", "总额", "Friday", "周五", "打车"]
        let rows = names.enumerated().map { number, name in
            CJ.object(["id": .string("r\(number)"), "title": .string(name), "amount": .string("0.25"),
                       "date": .string("2033-05-06")])
        }
        let data = f.data("ledger", collection: "records", fields: ["title","amount","date"], area: f.work.id, rows: rows)
        f.state.components.datasets[data.id] = data
        for name in names {
            let page = try await f.search(name.lowercased(), area: f.work.id)
            try #require(page.hits.count == 1)
            let source = page.hits[0].source
            #expect(source.position.hasPrefix("row:") && source.localOnly)
            let body = try await f.gateway.readWorkspace(source, caller: f.caller, in: f.state)
            #expect(body.contains("title: " + name) && body.contains("amount: 0.25"))
        }
    }

    @Test func cloudRequiresAnEligibleOwnerGrantAndLocalClassificationBeforeTruncation() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        let chat = Chat(title: "Home", role: .task)
        let adapter = RecordWorkspaceAdapter()
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        func visible(_ current: ServerState, local: Bool) async throws -> [WorkspaceCandidate] {
            let access = WorkspaceReadAccess(state: current, gateway: gateway, host: nil, store: nil,
                scope: try current.resolve(chat), device: f.manager.id, request: nil, local: local, area: nil,
                kind: .record, frozen: try adapter.freeze(in: current))
            return try await adapter.search("Review", access: access).hits
        }
        let titles = ["Review ordinary", "Review 病历", "Review 病历 护照号：A1234567",
                      "Review /private/synthetic", "Review /Users/synthetic",
                      "Review file:///tmp/test", "Review Bearer x", "Review " + String(repeating:"x", count: 500) + " 密码: synthetic"]
        state.components.datasets[f.dataset]?.records["records"] = titles.enumerated().map { index, title in
            .object(["id": .string("r\(index)"), "title": .string(title), "version": .int(1)])
        }
        state.components.datasets[f.dataset]?.records["records"]?.append(
            .object(["id": .string("marked"), "title": .string("Review ordinary marked"),
                     "sensitive": .bool(true), "version": .int(1)]))
        let before = try adapter.freeze(in: state)
        #expect(try await visible(state, local: false).isEmpty)
        state.bindings?[0].eligible = true
        let local = try await visible(state, local: true)
        #expect(local.map(\.title) == ["Review ordinary", "Review 病历", "Review 病历 护照号：A1234567", "Review ordinary marked"])
        #expect(local.map(\.source.localOnly) == [false, false, true, true])
        let cloud = try await visible(state, local: false)
        #expect(cloud.map(\.title) == ["Review ordinary", "Review 病历"])
        let ordinary = try #require(cloud.first?.source)
        #expect(!ordinary.localOnly && ordinary.binding == f.binding.id)
        #expect(!adapter.allows(ordinary, frozen: before, in: state))
        state.bindings?[0].generation = UUID()
        #expect(throws: (any Error).self) { try adapter.validate(ordinary, in: state) }
        state.components.settings[f.binding.id] = nil
        #expect(try await visible(state, local: false).isEmpty)
        let retained = try await visible(state, local: true)
        #expect(retained.map(\.title) == local.map(\.title))
        #expect(retained.allSatisfy { $0.source.localOnly })
    }

    @Test(arguments: [false, true])
    func automationSummariesNeverExposeInputOrPrivateResultsEvenToCreator(_ identified: Bool) async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        var create = f.request
        create["name"] = .string(identified ? "Test 病历 护照号：A1234567" : "Test 病历")
        state.bindings?[0].eligible = true
        try state.editAutomation(.object(create), device: f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        var rule = try state.automation(try #require(state.components.rules[id]))
        rule.result = .object(["value": .string("private-rule-output")])
        state.components.rules[id] = try .encoding(rule)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let draft = OptionsRequest(Chat(title: "Home", role: .task))
        let request = WorkspaceSearchRequest(workspace: f.workspace, draft: draft, query: "Test", kind: .rule)
        for device in [f.manager.id, f.creator.id] {
            let caller = WorkspaceCaller.page(device: device, draft: draft)
            let page = try await gateway.searchWorkspace(request, caller: caller, in: state)
            let hit = try #require(page.hits.first)
            #expect(hit.title == rule.name && hit.source.area == f.binding.area && hit.source.binding == f.binding.id)
            #expect(hit.source.localOnly == identified)
            let body = try await gateway.readWorkspace(hit.source, caller: caller, in: state)
            #expect(body.contains("ready") && !body.contains("private-rule-output") && !body.contains(rule.lock))
            var detached = state
            detached.bindings = []
            #expect(throws: (any Error).self) { try detached.validateWorkspaceSource(hit.source) }
        }
    }

    @Test func runSummaryUsesProjectOwnerWithoutProviderErrorsOrMessages() async throws {
        var f = Fixture()
        let project = Project(name: "Shared name", areaID: f.work.id)
        f.state.app.projects = [project]
        var chat = Chat(title: "Raw title", role: .task, projectID: project.id)
        let message = Message("private prompt", role: .user)
        chat.messages = [message]
        f.state.app.chats.append(chat)
        var run = Run(chatID: chat.id, input: message, modelID: nil)
        run.error = "private provider error"
        run.status = .failed
        f.state.runs = [run]
        let page = try await f.search("failed", kind: .run)
        let source = try #require(page.hits.first?.source)
        #expect(source.area == f.work.id && source.project == project.id && source.chat == chat.id)
        let text = try await f.gateway.readWorkspace(source, caller: f.caller, in: f.state)
        #expect(text.contains("failed") && !text.contains("private") && !text.contains("Raw title"))
        var restricted = f.state
        restricted.context.traces[run.id] = ContextTrace()
        restricted.context.traces[run.id]?.restricted = true
        #expect(throws: (any Error).self) { try restricted.validateWorkspaceSource(source) }
        f.state.app.projects[0].areaID = f.travel.id
        #expect(throws: (any Error).self) { try f.state.validateWorkspaceSource(source) }
    }
}
