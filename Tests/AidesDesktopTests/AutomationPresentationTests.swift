import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AutomationPresentationTests {
    private let area = UUID()

    private func client(paused: Bool = false, enabled: Bool = true, alwaysOn: Bool = false) async -> ComponentClient {
        let op = ComponentJSON.object(["id": .string("list"), "effects": .array([.string("read")]),
                                       "availability": .array([.string("automation")])])
        let package = ComponentJSON.object(["id": .string("app"), "memberAreas": .array([.string(area.uuidString)]),
            "pausedComponentAreas": .array(paused ? [.string(area.uuidString)] : []),
            "connectors": .object(["one": .object(["operations": .array([op])])])])
        let source = ComponentJSON.object(["id": .string("source"), "version": .number(1), "kind": .string("connector"),
            "installation": .string("app"), "area": .string(area.uuidString), "entry": .string("one"),
            "enabled": .bool(true), "operations": .array([.string("list")])])
        let catalog = ComponentJSON.object(["revision": .number(4), "installations": .array([package]),
            "workspaceID": .string(UUID().uuidString), "memberships": .bool(true),
            "areaEnabled": .bool(enabled), "bindings": .array([source])])
            .updating(alwaysOn ? "componentsAlwaysOn" : "componentPause", .number(1))
        let client = ComponentClient(area: area) { _ in catalog }
        await client.refresh(force: true)
        return client
    }

    private let rule = ComponentJSON.object(["id": .string("daily"), "binding": .string("source"), "bindingVersion": .number(1),
        "operation": .string("list"), "trigger": .string("schedule"), "enabled": .bool(true), "configuredEnabled": .bool(true),
        "timeZone": .string("Asia/Shanghai"), "schedule": .string("10:30"), "nextTrigger": .number(1_700_000_000),
        "budget": .number(2), "spent": .number(1), "status": .string("completed")])

    @Test func pausedAcrossDevicesAndChangedGrantBlockExecution() async {
        let active = await client()
        #expect(AreaRulePolicy.sources(in: active).count == 1)
        let ready = AutomationPresentation(rule, client: active)
        #expect(ready.next != nil && ready.canRun && ready.canToggle)
        let otherMac = await client(paused: true)
        #expect(AreaRulePolicy.sources(in: otherMac).isEmpty)
        let paused = AutomationPresentation(rule, client: otherMac)
        #expect(!paused.canRun && paused.next == nil && paused.blockage == ComponentClient.hostUpdateHint)
        #expect(paused.canToggle)
        let off = rule.updating("configuredEnabled", .bool(false))
        #expect(!AutomationPresentation(off, client: otherMac).canToggle)
        let changed = AutomationPresentation(rule.updating("bindingVersion", .number(2)), client: active)
        #expect(changed.binding == nil && changed.next == nil && !changed.canRun)
        let areaPaused = AutomationPresentation(rule, client: await client(enabled: false))
        #expect(!areaPaused.canRun && !areaPaused.canToggle)
        #expect(areaPaused.blockage == ComponentClient.hostUpdateHint)
    }

    @Test func migrationNeverPresentsAClosedRuleAsRunnableAfterItsSourceIsEnabled() async {
        let active = await client(alwaysOn: true)
        let off = rule.updating("enabled", .bool(false)).updating("configuredEnabled", .bool(false))
            .updating("status", .string("paused"))
        let display = AutomationPresentation(off, client: active)
        #expect(display.canToggle && !display.canRun && display.next == nil)
        #expect(display.blockage == nil && display.status == L10n.text("Paused"))
    }

    @Test func unknownAndExhaustedRunsNeverAdvertiseANextTrigger() async {
        let active = await client()
        let exhausted = AutomationPresentation(rule.updating("spent", .number(2)), client: active)
        #expect(!exhausted.canRun && exhausted.next == nil)
        let legacy = AutomationPresentation(rule.updating("nextTrigger", nil), client: active)
        #expect(legacy.next == nil && legacy.canRun)
        let limited = rule.updating("retryAfter", .number(2_000_000_000))
        #expect(!AutomationPresentation(limited, client: active, now: .init(timeIntervalSince1970: 1_900_000_000)).canRun)
        for status in ["running", "queued", "interrupted", "revoked", "unknown"] {
            let display = AutomationPresentation(rule.updating("status", .string(status)), client: active)
            #expect(!display.canRun)
            if status != "running" { #expect(display.next == nil) }
        }
    }

    @Test func scheduledInstantsRespectLocalDateAndRuleZone() throws {
        let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let london = try #require(TimeZone(identifier: "Europe/London"))
        let locale = Locale(identifier: "en_GB")
        let instant = 1_704_153_600 // Jan 2, 2024 at 00:00 UTC
        let time = AutomationPresentation.timestamp(instant, zone: shanghai.identifier, local: london, locale: locale)
        #expect(time.contains("8:00") && time.contains("0:00"))
        #expect(time.contains(shanghai.identifier) && time.contains(london.identifier))
        #expect(!AutomationPresentation.timestamp(instant, zone: london.identifier, local: london, locale: locale).contains("\n"))
        #expect(!AreaRulePolicy.schedule(rule, language: .simplifiedChinese).contains(" · "))
    }
}

extension AutomationPresentationTests {
    @Test func workspaceEventsRefreshRunStateEvenAtTheSameConfigurationRevision() async {
        var reads = 0
        let client = ComponentClient(area: area) { request in
            let revision = ComponentJSON.number(4)
            if request["action"] == .string("revision") { return .object(["revision": revision]) }
            reads += 1
            let status = reads == 1 ? "queued" : "running"
            return .object(["revision": revision, "installations": .array([]),
                            "rules": .array([.object(["id": .string("test"), "status": .string(status)])])])
        }
        await client.refresh()
        let epoch = client.epoch
        await client.refresh()
        #expect(reads == 1 && client.rules.first?.text("status") == "queued")
        await client.refresh(refreshRuns: true)
        #expect(reads == 2 && client.rules.first?.text("status") == "running")
        #expect(client.epoch == epoch && client.revision == 4)
    }
}

extension AutomationPresentationTests {
    @Test func draftAndScheduleKeepTheSelectedWallTimeAcrossDST() throws {
        let clock = AutomationDraftClock(zone: try #require(TimeZone(identifier: "Australia/Melbourne")))
        let parser = ISO8601DateFormatter()
        let time = try #require(parser.date(from: "2024-10-04T16:30:00Z"))
        #expect(clock.wallTime(time) == "02:30")
        // Melbourne skips 02:30 on Oct 6. The next real 02:30 is Monday.
        let preview = try #require(clock.preview(time, weekday: 0, after: time))
        #expect(parser.string(from: preview) == "2024-10-06T15:30:00Z")
        let sunday = try #require(clock.preview(time, weekday: 1, after: time))
        #expect(parser.string(from: sunday) == "2024-10-12T15:30:00Z")
    }
}
