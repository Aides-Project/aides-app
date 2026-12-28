#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

private final class AboutMeRunnerLocator {}

struct AboutMeRuleTests {
    @Test func recordNoticeUsesItsOwnTimeRegardlessOfNewScheduleDefaults() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let base = await f.service.store.snapshot()
        let format = ISO8601DateFormatter()
        for (day, utc) in [("2027-01-06", "16:45"), ("2027-07-07", "15:45")] {
            let start = try #require(format.date(from: day + "T00:00:00Z"))
            let due = try #require(format.date(from: day + "T" + utc + ":00Z"))
            let seconds = Int(due.timeIntervalSince1970)
            for hasDefault in [false, true] {
                var state = base
                if hasDefault {
                    try state.editAboutMe(.init(workspace: f.workspace, field: .scheduleTimeZone, revision: 0,
                                               action: .set("Asia/Tokyo")), device: f.host.id)
                }
                state.components.datasets[f.dataset]?.records["records"] = [
                    .object(["id": .string("one"), "version": .int(1), "title": .string("Due"), "date": .string(day)])
                ]
                var body = f.record
                body["timeZone"] = .string("America/Los_Angeles")
                body["time"] = .string("08:45")
                var leaked = body
                leaked["scheduleZoneRevision"] = .int(1)
                #expect(throws: (any Error).self) {
                    try state.editAutomation(.object(leaked), device: f.creator.id, now: start)
                }
                try state.editAutomation(.object(body), device: f.creator.id, now: start)
                let id = try #require(state.components.rules.keys.first)
                try state.editAboutMe(.init(workspace: f.workspace, field: .scheduleTimeZone,
                                           revision: hasDefault ? 1 : 0, action: .set("Europe/London")), device: f.host.id)
                let rule = try state.automation(#require(state.components.rules[id]))
                #expect(rule.timeZone == "America/Los_Angeles" && rule.notification?.time == "08:45")
                #expect(rule.schedule == nil && rule.weekday == nil && rule.recipient == f.manager.id)
                let poll = CJ.object(["action": .string("notices"), "workspace": .id(f.workspace),
                                      "permission": .string("authorized")])
                try state.advanceNotices(id, now: seconds - 1)
                #expect(try state.notices(poll, device: f.manager.id, now: seconds - 1)["items"]?.list.isEmpty == true)
                try state.advanceNotices(id, now: seconds)
                #expect(try state.notices(poll, device: f.manager.id, now: seconds)["items"]?.list.count == 1)
            }
        }
    }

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
    @Test func pairedSchedulePreviewStorageAndReceiptsAgreeAcrossSeasons() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let state = await f.service.store.snapshot()
        let id = try #require(state.workspaceID)
        let format = ISO8601DateFormatter()
        for (start, day, zone, offset) in [
            ("2027-01-04", "2027-01-06", "Asia/Tokyo", 0),
            ("2027-01-04", "2027-01-06", "America/Los_Angeles", 17),
            ("2027-07-05", "2027-07-07", "Asia/Tokyo", 0),
            ("2027-07-05", "2027-07-07", "America/Los_Angeles", 16)
        ] {
            var live = state
            let now = try #require(format.date(from: start + "T12:00:00Z"))
            let midnight = try #require(format.date(from: day + "T00:00:00Z"))
            let at = midnight.addingTimeInterval(Double(offset * 3600))
            let due = Int(at.timeIntervalSince1970)
            var request = f.request
            request["trigger"] = .string("schedule")
            request["schedule"] = .string("09:00")
            request["timeZone"] = .string(zone)
            request["weekday"] = .int(4)
            request["budget"] = .int(2)
            request["workspaceID"] = .id(id)
            if zone == "Asia/Tokyo" {
                try live.editAboutMe(.init(workspace: id, field: .scheduleTimeZone, revision: 0, action: .set(zone)),
                                     device: f.manager.id)
                request["scheduleZoneRevision"] = .int(1)
            }
            try live.editAutomation(.object(request), device: f.creator.id, now: now)
            let ruleID = try #require(live.components.rules.keys.first)
            let original = try #require(live.components.rules[ruleID])
            #expect(original["scheduleZoneRevision"] == nil && original["next"] == .int(due))
            if zone == "Asia/Tokyo" {
                try live.editAboutMe(.init(workspace: id, field: .scheduleTimeZone, revision: 1, action: .clear),
                                     device: f.host.id)
            }
            let accepted = try #require(live.components.rules[ruleID])
            #expect(accepted == original)
            for device in [f.host.id, f.creator.id, f.manager.id] {
                #expect(live.automationProjection(accepted, device: device)?["nextTrigger"] == .int(due))
            }
            let claimed = try #require(try live.claimAutomation(ruleID, now: at))
            let event = try #require(claimed.current)
            let clock = try ComponentClock.context(at: at, zone: claimed.timeZone, locale: "en")
            #expect(clock["today"] == .string(day) && clock["timeZone"] == .string(zone))
            #expect(clock["preferredName"] == nil && clock["scheduleZoneRevision"] == nil)
            try live.finishAutomation(ruleID, event: event, result: .object([:]), now: at)
            let raw = try #require(live.components.rules[ruleID])
            let result = try #require(live.automationProjection(raw, device: f.creator.id))
            #expect(result["recentRuns"]?.list.first == .object(["started": .int(due), "status": .string("completed")]))
            #expect(result["nextTrigger"] == .int(due + 7 * 86400))
        }
    }
    @Test(arguments: ["2027-01-06", "2027-07-07"], [false, true])
    func hostExecutesLocalComponentAtTokyoMidnightUTC(_ day: String, script: Bool) async throws {
        let f = try await AutomationAuthorizationTests.Fixture(clockScript: script)
        defer { f.dispose() }
        let tick = try #require(ISO8601DateFormatter().date(from: day + "T00:00:00Z"))
        let service = f.service
        let runtime = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let id = try await service.store.update { state in
            try state.editAboutMe(.init(workspace: f.workspace, field: .scheduleTimeZone, revision: 0,
                                        action: .set("Asia/Tokyo")), device: f.manager.id)
            let profile = try state.aboutMe(workspace: f.workspace, device: f.creator.id)
            var request = f.request
            request["trigger"] = .string("schedule")
            request["schedule"] = .string("09:00")
            request["weekday"] = .int(4)
            request["timeZone"] = .string(try #require(profile.scheduleTimeZone.value))
            request["scheduleZoneRevision"] = .int(profile.scheduleTimeZone.revision)
            try state.editAutomation(.object(request), device: f.creator.id, now: tick.addingTimeInterval(-3600))
            let id = try #require(state.components.rules.keys.first)
            try state.editAboutMe(.init(workspace: f.workspace, field: .scheduleTimeZone, revision: 1,
                                        action: .set("UTC")), device: f.manager.id)
            return id
        }
        try await service.automationTick(gateway: runtime, now: tick.addingTimeInterval(-1))
        #expect(await service.store.snapshot().components.rules[id]?["spent"] == .int(0))
        let executable = Bundle(for: AboutMeRunnerLocator.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("AidesComponentRunner")
        try await ComponentClock.$fixtureInstant.withValue(tick) {
            try await service.automationTick(gateway: runtime, now: tick, delivery: ComponentDelivery(testRunnerURL: executable))
        }
        try await service.automationTick(gateway: runtime, now: tick.addingTimeInterval(1))
        let final = await service.store.snapshot()
        let raw = try #require(final.components.rules[id])
        #expect(raw["executor"] == .id(f.host.id) && raw["spent"] == .int(1))
        #expect(raw["modelCalls"] == .int(0) && raw["timeZone"] == .string("Asia/Tokyo"))
        let value = try #require(raw["result"])
        if script {
            #expect(value["day"] == .string(day) && value["zone"] == .string("Asia/Tokyo"))
            #expect(value["instant"] == .string(tick.ISO8601Format()) && value["profile"] == .bool(false))
        } else {
            #expect(String(decoding: try JSONEncoder().encode(value), as: UTF8.self).contains("Only on target"))
        }
        let due = Int(tick.timeIntervalSince1970)
        let actual = try #require(final.automationProjection(raw, device: f.manager.id))
        #expect(actual["recentRuns"]?.list == [.object(["started": .int(due), "status": .string("completed")])])
        #expect(actual["nextTrigger"] == .int(due + 604800))
    }
}
#endif
