import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentCapabilitySummaryTests {
    private let area = UUID()
    private let installation = UUID()
    private let binding = UUID()

    private var item: ComponentJSON {
        let source = ComponentJSON.object(["connections": .array([.object(["id": .string("account")])]),
            "operations": .array([.object(["id": .string("sync"), "connection": .string("account")]),
                                  .object(["id": .string("local")])])])
        return .object(["id": .string(installation.uuidString), "memberAreas": .array([.string(area.uuidString)]),
                        "connectors": .object(["search": source, "collection": source])])
    }

    private var skill: ComponentJSON {
        .object(["entry": .string("plan"), "kind": .string("skill"), "status": .string("ready"),
                 "unchanged": .bool(true), "binding": .string(binding.uuidString), "version": .number(2)])
    }

    private func source(_ id: String) -> ComponentJSON {
        .object(["entry": .string(id), "kind": .string("connector"), "status": .string("needsChoice"),
                 "reason": .string("account"), "selected": .array([.string("read")])])
    }

    private func client(accounts: [ComponentJSON] = [], enabled: Bool = true) async -> ComponentClient {
        let grant = skill.updating("id", skill["binding"]).updating("enabled", .bool(true))
            .updating("area", .string(area.uuidString)).updating("installation", item["id"])
        let catalog = ComponentJSON.object(["workspaceID": .string(UUID().uuidString), "revision": .number(4),
            "memberships": .bool(true), "areaEnabled": .bool(enabled), "bindings": .array([grant]),
            "connections": .array(accounts), "installations": .array([item])])
        let client = ComponentClient(area: area) { request in
            #expect(request["action"] == .string("catalog"))
            return catalog
        }
        await client.refresh(force: true)
        return client
    }

    @Test func independentSkillAndSharedServiceBlocker() async throws {
        let first = source("search"), second = source("collection")
        let page = ComponentJSON.object(["entry": .string("results"), "kind": .string("view"),
            "status": .string("needsChoice"), "reason": .string("dependency"),
            "dependencies": .array([.string(first.activationKey), .string(second.activationKey)])])
        let summary = ComponentCapabilitySummary(rows: [page, first, skill, second], item: item, client: await client(),
            services: .init(["search": .approval, "collection": .approval]), pending: [])
        #expect(summary.active == [skill])
        #expect(summary.groups.count == 1)
        let group = try #require(summary.group(for: page))
        #expect(group.id == "approval")
        #expect(group.rows == [page, first, second])
        #expect(group.serviceBlocked && !group.canConnect && !group.canChooseSource)
    }

    @Test func accountPickerIsIsolatedAndDoesNotSuggestAnotherSignIn() async {
        let first = source("search"), second = source("collection")
        let existing = ComponentJSON.object(["id": .string(UUID().uuidString), "entry": .string("search"),
            "installation": .string(installation.uuidString), "declaration": .string("account")])
        let foreign = existing.updating("installation", .string(UUID().uuidString))
            .updating("id", .string(UUID().uuidString)).updating("entry", second["entry"])
        let summary = ComponentCapabilitySummary(rows: [first, second], item: item,
            client: await client(accounts: [existing, foreign]),
            services: .init(["search": .approval, "collection": .connect]), pending: [])
        #expect(summary.group(for: first)?.canChooseSource(first) == true)
        #expect(summary.group(for: first)?.canChooseSource(second) == false)
        #expect(summary.group(for: first)?.canConnect(first) == false)
        #expect(summary.group(for: second)?.canConnect(second) == true)
        #expect(summary.group(for: second)?.canChooseSource(second) == false)
    }

    @Test func mixedOperationsKeepTheirOwnReasons() async {
        let selected = ComponentJSON.object(["id": .string("read"), "selected": .bool(true), "available": .bool(true)])
        let locked = selected.updating("id", .string("add")).updating("available", .bool(false))
            .updating("reason", .string("account"))
        let local = locked.updating("id", .string("save")).updating("reason", .string("file"))
        let row = source("search").updating("status", .string("ready"))
            .updating("options", .array([selected, locked, local]))
        let summary = ComponentCapabilitySummary(rows: [row], item: item, client: await client(),
            services: .init(["search": .approval]), pending: [])
        #expect(summary.ready == [row])
        #expect(summary.active.isEmpty)
        #expect(summary.group(for: row, option: selected) == nil)
        #expect(summary.group(for: row, option: locked)?.serviceBlocked == true)
        #expect(summary.group(for: row, option: local)?.id == "file")
        #expect(summary.group(for: row)?.canChooseSource(row) == true)
        #expect(summary.group(for: row)?.canConnect(row) == false)
        let mixed = row.updating("options", .array([selected, locked]))
        let partial = ComponentCapabilitySummary(rows: [mixed], item: item, client: await client(),
            services: .init(["search": .approval]), pending: [])
        #expect(partial.group(for: mixed)?.id == "partial")
        #expect(partial.group(for: mixed, option: locked)?.id == "approval")
        #expect(partial.group(for: mixed, option: selected) == nil)
    }

    @Test func turnedOffLocalOperationsRemainSelectableDuringServiceReview() async {
        let local = ComponentJSON.object(["id": .string("local"), "selected": .bool(false)])
        let remote = local.updating("id", .string("sync"))
        let row = source("search").updating("status", .string("disabled")).updating("reason", .string("disabled"))
            .updating("options", .array([local, remote]))
        let summary = ComponentCapabilitySummary(rows: [row], item: item, client: await client(),
            services: .init(["search": .approval]), pending: [])
        #expect(summary.off == [row])
        #expect(summary.group(for: row, option: local) == nil)
        #expect(summary.group(for: row, option: remote)?.serviceBlocked == true)
        let paused = ComponentCapabilitySummary(rows: [skill, row], item: item, client: await client(enabled: false),
            services: .init(), pending: [])
        #expect(paused.active.isEmpty)
        #expect(paused.group(for: skill)?.id == "legacyRestriction")
        #expect(paused.group(for: skill)?.title == ComponentClient.hostUpdateHint)
    }

    @Test func unreadApprovalAndChangedBindingsDoNotClaimAvailability() async {
        let client = await client()
        let receipt = ComponentJSON.object(["area": .string(area.uuidString), "binding": .string(binding.uuidString),
            "version": .number(2), "status": .string("waiting")])
        for pending: [ComponentJSON]? in [nil, [receipt]] {
            let state = ComponentCapabilitySummary(rows: [skill], item: item, client: client, services: .init(), pending: pending)
            #expect(state.active.isEmpty)
            #expect(state.group(for: skill)?.id == (pending == nil ? "unknown" : "pendingApproval"))
        }
        let stale = skill.updating("version", .number(3))
        let off = source("collection").updating("status", .string("disabled")).updating("reason", .string("disabled"))
        let state = ComponentCapabilitySummary(rows: [stale, off, source("search")], item: item,
                                               client: client, services: .init(), pending: [])
        #expect(state.active.isEmpty)
        #expect(state.group(for: stale)?.id == "unknown")
        #expect(state.group(for: source("search"))?.id == "serviceUnknown")
        #expect(state.off == [off])
        client.invalidate()
        let invalid = ComponentCapabilitySummary(rows: [skill], item: item, client: client, services: .init(), pending: [])
        #expect(invalid.active.isEmpty)
        #expect(invalid.group(for: skill)?.id == "unknown")
    }
}
