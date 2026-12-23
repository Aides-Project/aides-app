#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountMetadataRouteTests {
    @Test func pairedEditsOnlyTouchMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let school = try await f.connect()
        _ = try await f.bind(school, in: f.area)
        let personal = try await f.connect()
        let initial = await f.service.store.snapshot()
        let id = try #require(initial.accounts.links[school.id]?.account)
        let other = try #require(initial.accounts.links[personal.id]?.account)
        var fields: [String:CJ] = ["workspaceID": .id(school.workspace), "account": .id(id),
            "name": .string("  University of Sydney  "), "expectedExpiry": .string("2024-02-29"),
            "reminderEnabled": .bool(true)]
        for category in AccountCategory.allCases {
            fields["category"] = .string(category.rawValue)
            _ = try await f.manage("accountMetadata", fields, as: f.remote.id)
            let value = try await f.manage("accounts", ["workspaceID": .id(school.workspace)])
            let summary = try #require(value["accounts"]?.list.first { $0["id"]?.uuid == id })
            #expect(summary["name"] == .string("University of Sydney"))
            #expect(summary["expectedExpiry"] == .string("2024-02-29"))
            #expect(summary["category"] == fields["category"])
            #expect(summary["reminderEnabled"] == .bool(true))
            #expect(summary["connections"]?.list.first?["status"] == .string("active"))
        }
        fields["category"] = .null
        fields["expectedExpiry"] = .null
        fields["reminderEnabled"] = .bool(false)
        _ = try await f.manage("accountMetadata", fields)
        let after = await f.service.store.snapshot()
        let account = try #require(after.accounts.identities[id])
        #expect(account.category == nil && account.expectedExpiry == nil && !account.reminderEnabled)
        #expect(after.accounts.identities[other] == initial.accounts.identities[other])
        #expect(account.generation == initial.accounts.identities[id]?.generation)
        #expect(after.accounts.links == initial.accounts.links)
        #expect(after.components.connections == initial.components.connections)
        #expect(after.components.settings == initial.components.settings)
        #expect(try CJ.encoding(after.bindings) == CJ.encoding(initial.bindings))
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        var stale = fields
        stale["action"] = .string("accountMetadata")
        stale["revision"] = .int(initial.contextRevision ?? 0)
        await #expect(throws: (any Error).self) {
            try await gateway.manage(.object(stale), device: f.owner.id, service: f.service)
        }
        for (key, value) in [("workspaceID", CJ.id(UUID())), ("account", .id(UUID())), ("name", .string("  ")),
                             ("category", .string("admin")), ("expectedExpiry", .string("2023-02-29")),
                             ("reminderEnabled", .string("true")), ("paused", .bool(true)), ("scopes", .array([]))] {
            var invalid = fields
            invalid[key] = value
            await #expect(throws: (any Error).self) { try await f.manage("accountMetadata", invalid) }
        }
        let failed = await f.service.store.snapshot()
        #expect(failed.accounts == after.accounts && failed.contextRevision == after.contextRevision)
        _ = try await f.service.revoke(f.remote.id, deviceID: f.owner.id)
        await #expect(throws: (any Error).self) { try await f.manage("accountMetadata", fields, as: f.remote.id) }
    }

    @Test func concurrentClaimsPersistAndRemainPrivate() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let first = try await f.connect()
        let id = try #require(await f.service.store.snapshot().accounts.links[first.id]?.account)
        let day = AccountExpiryDay.day(.now + 3 * 86400, in: .gmt)
        let fields: [String:CJ] = ["workspaceID": .id(first.workspace), "account": .id(id),
            "name": .string("University of Sydney"), "expectedExpiry": .string(day),
            "reminderEnabled": .bool(true), "category": .string("education")]
        _ = try await f.manage("accountMetadata", fields)
        let query: [String:CJ] = ["workspaceID": .id(first.workspace), "timeZone": .string("UTC")]
        let poll = try await f.manage("accountReminders", query, as: f.remote.id)
        let event = try #require(poll["items"]?.list.first?["event"])
        let claims = query.merging(["event": event, "permission": .string("authorized")]) { _, new in new }
        await #expect(throws: (any Error).self) {
            try await f.manage("claimAccountReminder", claims.merging(["permission": .string("denied")]) { _, new in new }, as: f.remote.id)
        }
        let wrongDevice = try await f.manage("claimAccountReminder", claims)
        #expect(wrongDevice["confirmed"] == .bool(false))
        async let left = f.manage("claimAccountReminder", claims, as: f.remote.id)
        async let right = f.manage("claimAccountReminder", claims, as: f.remote.id)
        let replies = try await [left, right]
        #expect(replies.filter { $0["confirmed"] == .bool(true) }.count == 1)
        let state = try #require(try StateStore<ServerState>.readExisting(directory: root))
        let again = try state.accountReminders(.object(query), device: f.remote.id)
        #expect(again["items"]?.list.first?["claimed"] == .bool(true))
        #expect(state.contextRevision == poll["revision"]?.intValue)
        let host = try await f.manage("accountReminders", query)
        #expect(host["items"]?.list.first?["claimed"] == .bool(false))
        #expect(host["items"]?.list.first?["event"] != event)
        let account = try await f.manage("accounts", ["workspaceID": .id(first.workspace)])
        #expect(account["accounts"]?.list.first?["reminder"] == nil)
        #expect(String(describing: poll).contains("University") == false)
        let modified = fields.merging(["expectedExpiry": .string(AccountExpiryDay.day(.now + 4 * 86400, in: .gmt))]) { _, new in new }
        _ = try await f.manage("accountMetadata", modified)
        let replacement = try await f.manage("accountReminders", query, as: f.remote.id)
        #expect(replacement["items"]?.list.first?["claimed"] == .bool(false))
        #expect(replacement["items"]?.list.first?["event"] != event)
        _ = try await f.manage("accountMetadata", fields)
        let restored = try await f.manage("accountReminders", query, as: f.remote.id)
        #expect(restored["items"]?.list.first?["claimed"] == .bool(true))
        _ = try await f.service.revoke(f.remote.id, deviceID: f.owner.id)
        await #expect(throws: (any Error).self) { try await f.manage("accountReminders", query, as: f.remote.id) }
    }

    @Test func dateWindowsAndInactiveAccountsRejectLateDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let first = try await f.connect()
        var state = await f.service.store.snapshot()
        let id = try #require(state.accounts.links[first.id]?.account)
        state.accounts.identities[id]?.expectedExpiry = "2026-03-14"
        let now = try #require(ISO8601DateFormatter().date(from: "2026-03-07T07:59:59Z"))
        let query = CJ.object(["workspaceID": .id(first.workspace), "timeZone": .string("Australia/Sydney")])
        let west = CJ.object(["workspaceID": .id(first.workspace), "timeZone": .string("America/Los_Angeles")])
        let due = try state.accountReminders(query, device: f.remote.id, now: now)
        let event = try #require(due["items"]?.list.first?["event"])
        #expect(try state.accountReminders(west, device: f.remote.id, now: now)["items"] == .array([]))
        #expect(try state.accountReminders(west, device: f.remote.id, now: now + 1)["items"]?.list.first?["event"] == event)
        #expect(try state.accountReminders(query, device: f.remote.id, now: now + 8 * 86400)["items"] == .array([]))
        #expect(state.accountState(first.id) == .active)
        let claim = CJ.object(["workspaceID": .id(first.workspace), "timeZone": .string("UTC"), "event": event])
        func blocked(_ edit: (inout ServerState) -> Void) throws {
            var copy = state
            edit(&copy)
            #expect(try copy.accountReminders(query, device: f.remote.id, now: now)["items"] == .array([]))
            let result = try copy.claimAccountReminder(claim, device: f.remote.id, now: now)
            #expect(result["confirmed"] == .bool(false))
        }
        try blocked { $0.accounts.identities[id]?.paused = true }
        try blocked { $0.accounts.links[first.id]?.paused = true }
        try blocked { $0.accounts.links[first.id]?.status = .disconnected }
        try blocked { $0.accounts.identities[id]?.reminderEnabled = false }
        try blocked { $0.accounts.identities[id]?.expectedExpiry = nil }
        try blocked { $0.accounts.identities[id] = nil }
        try blocked { $0.components.connections[first.id] = nil; $0.reconcileAccounts() }
    }
}
#endif
