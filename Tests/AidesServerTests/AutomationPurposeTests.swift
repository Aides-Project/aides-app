import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AutomationPurposeTests {
    static let all = Set(DataPurpose.allCases)

    static func grant(_ purposes: Set<DataPurpose> = all, source: String = "readwise",
                      until: Date = .now.addingTimeInterval(600)) -> DataPurposeGrant {
        DataPurposeGrant(source: source, expiresAt: until, platform: all, user: purposes,
                         resource: all, selection: all, sensitivity: all)
    }

    @Test(arguments: DataPurpose.allCases)
    func automaticCheckpointAndSummaryAreIndependent(_ denied: DataPurpose) throws {
        let live = Self.grant(Self.all.subtracting([denied]))
        let checkpoint = try? AutomationAuthority.pins(live, summarizing: false)
        let summary = try? AutomationAuthority.pins(live, summarizing: true)
        #expect((checkpoint == nil) == [.storage, .automation].contains(denied))
        #expect((summary == nil) == [.storage, .automation, .localModel].contains(denied))
    }

    @Test func oldResultsCannotRenewTheirRetentionOrChangeSources() throws {
        let expiry = Date.now.addingTimeInterval(180)
        let prior = Self.grant(until: expiry)
        let live = Self.grant()
        #expect(try AutomationAuthority.pins(live, summarizing: false) ==
                AutomationAuthority.pins(prior, summarizing: false))
        #expect(try AutomationAuthority.pins(nil, summarizing: false).isEmpty)
        let auth = AutomationAuthority(lock: "pinned", grant: live)
        try auth.check(prior, retained: true)
        try auth.check(nil, retained: false)
        #expect(throws: ComponentAdapterError.denied) { try auth.check(nil, retained: true) }
        #expect(throws: ComponentAdapterError.denied) { try auth.check(prior, retained: true, now: expiry) }
        #expect(throws: ComponentAdapterError.denied) { try auth.check(Self.grant(source: "dropbox"), retained: true) }
        let narrower = AutomationAuthority(lock: "pinned", grant: Self.grant([.storage, .automation]))
        #expect(throws: ComponentAdapterError.denied) { try narrower.check(prior, retained: true) }
        let expired = AutomationAuthority(lock: "expired", grant: Self.grant(until: .distantPast))
        #expect(throws: ComponentAdapterError.denied) { try expired.check(nil, retained: false) }
        let legacy = AutomationAuthority(lock: "legacy", grant: nil)
        try legacy.check(nil, retained: true)
        #expect(throws: ComponentAdapterError.denied) { try legacy.check(prior, retained: true) }
    }
}

#if DEBUG
extension AutomationPurposeTests {
    @Test func missingLiveAuthorityRejectsDispatchAndLateStorage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let account = try await fixture.connect()
        let (binding, _) = try await fixture.bind(account, in: fixture.area)
        _ = try await fixture.manage("automate", ["binding":.id(binding.id), "name":.string("Refresh"),
            "operation":.string("refresh"), "network":.bool(true), "budget":.int(3),
            "trigger":.string("schedule"), "schedule":.string("14:00"),
            "input":.object([:]), "timeZone":.string("UTC")], as: fixture.remote.id)
        var state = await fixture.service.store.snapshot()
        let id = try #require(state.components.rules.keys.first)
        _ = try state.enqueueAutomation(.object(["action":.string("runRule"), "rule":.id(id),
            "requestID":.id(UUID())]), device: fixture.remote.id, now: .now)
        var rule = try #require(try state.claimAutomation(id, now: .now))
        let event = try #require(rule.current)
        // Simulate reopening a cache after losing the managed route. It cannot
        // silently become an unrestricted legacy result, even on the same binding.
        rule.purposeGrant = Self.grant()
        state.components.rules[id] = try .encoding(rule)
        #expect(throws: ComponentAdapterError.denied) { try state.ownedRule(id, event: event) }
        try state.finishAutomation(id, event: event, result: .object(["private":.string("synthetic")]))
        let saved = try state.automation(#require(state.components.rules[id]))
        #expect(!saved.enabled && saved.status == .revoked && saved.result == nil)
        #expect(state.components.sync?[id] == nil)
    }

    @Test func cleanupRetiresQueueCacheAndCursorButPreservesUnrelatedRules() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let account = try await fixture.connect()
        let (binding, _) = try await fixture.bind(account, in: fixture.area)
        _ = try await fixture.manage("automate", ["binding":.id(binding.id), "name":.string("Refresh"),
            "operation":.string("refresh"), "network":.bool(true), "budget":.int(3),
            "trigger":.string("schedule"), "schedule":.string("14:00"),
            "input":.object([:]), "timeZone":.string("UTC")], as: fixture.remote.id)
        var state = await fixture.service.store.snapshot()
        let id = try #require(state.components.rules.keys.first)
        var rule = try state.automation(#require(state.components.rules[id]))
        try rule.enqueue(key: "dedup", now: 0)
        rule.result = .string("synthetic-provider-row")
        rule.lastRefresh = 10
        rule.etag = "synthetic-tag"
        let deadline = Date.now.addingTimeInterval(30)
        rule.purposeGrant = Self.grant(until: deadline)
        state.components.rules[id] = try .encoding(rule)
        let unrelated = UUID()
        state.components.rules[unrelated] = .object(["name": .string("unrelated")])
        var checkpoint = SyncCheckpoint(lock: rule.lock, queryVersion: "v1", mode: .delta, selector: nil)
        try checkpoint.accept(.page([.upsert("id", .string("sample"))], next: "cursor", baseline: nil))
        try state.components.saveCheckpoint(checkpoint, for: id)
        #expect(!state.hasExpiredAutomationData(now: deadline.addingTimeInterval(-1)))
        #expect(state.hasExpiredAutomationData(now: deadline))
        #expect(rule.visibleResult(in: state, to: fixture.remote.id) == nil)
        let firstPass = state.pruneAutomationData(now: deadline)
        let secondPass = state.pruneAutomationData(now: deadline)
        #expect(firstPass)
        #expect(!secondPass)
        let cleaned = try state.automation(#require(state.components.rules[id]))
        #expect(cleaned.result == nil && cleaned.etag == nil && cleaned.lastRefresh == nil)
        #expect(cleaned.pending.isEmpty && cleaned.events.count == 1 && cleaned.purposeGrant == nil)
        #expect(state.components.sync?[id] == nil)
        #expect(state.components.rules[unrelated]?["name"] == .string("unrelated"))
    }
}
#endif
