#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AboutMeRuleTests {
    @Test func actualClaimDoesNotRepeatAndAuthorizationKeepsTheOriginalZone() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (binding, _) = try await f.bind(account, in: f.area)
        let base = await f.service.store.snapshot()
        let id = try #require(base.workspaceID)
        let first = try #require(ISO8601DateFormatter().date(from: "2026-04-04T15:30:00Z"))
        for weekly in [false, true] {
            var state = base
            let zone = "Australia/Melbourne"
            try state.editAboutMe(.init(workspace: id, field: .scheduleTimeZone, revision: 0, action: .set(zone)), device: f.owner.id)
            var body: [String:CJ] = ["action": .string("automate"), "binding":.id(binding.id), "workspaceID":.id(id),
                "name":.string("Refresh"), "operation":.string("refresh"), "budget":.int(8), "network":.bool(true),
                "trigger":.string("schedule"), "schedule":.string("02:30"), "input":.object([:]), "timeZone":.string(zone),
                "scheduleZoneRevision":.int(1)]
            if weekly { body["weekday"] = .int(1) }
            let payload = CJ.object(body)
            try state.editAutomation(payload, device: f.remote.id, now: first.addingTimeInterval(-10))
            try state.editAboutMe(.init(workspace: id, field: .scheduleTimeZone, revision: 1, action: .clear), device: f.owner.id)
            state.components.rules.removeAll()
            #expect(throws: (any Error).self) { try state.editAutomation(payload, device: f.remote.id) }
            // An explicit override after clearance is an ordinary approved schedule.
            body["scheduleZoneRevision"] = nil
            try state.editAutomation(.object(body), device: f.remote.id, now: first.addingTimeInterval(-10))
            var rule = try state.automation(#require(state.components.rules.values.first))
            #expect(rule.timeZone == zone && rule.next == Int(first.timeIntervalSince1970))
            let claim = try rule.claim(in: state, at: first.addingTimeInterval(0.001))
            #expect(claim != nil)
            #expect(rule.spent == 1)
            rule.current = nil
            rule.status = .ready
            let second = try rule.claim(in: state, at: first.addingTimeInterval(3600))
            #expect(second == nil && rule.spent == 1)
        }
    }
}
#endif
