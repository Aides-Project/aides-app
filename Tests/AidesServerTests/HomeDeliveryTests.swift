import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeDeliveryTests {
    /// The calendar is host-owned. Move the selected row through the ordinary
    /// dataset transaction, retaining its identity and signed link.
    private func moveEvent(_ fixture: HomeLinksTests.Fixture, on service: AidesService,
                           to date: Date, zone: String) async throws {
        let dataset = fixture.dataset
        try await service.store.update { state in
            var data = try #require(state.components.datasets[dataset])
            let installation = try #require(data.manager)
            var row = try #require(data.records["events"]?.first { $0["id"] == .string("pinned") }?.objectValue)
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            let timeZone = try #require(TimeZone(identifier: zone))
            format.timeZone = timeZone
            format.dateFormat = "yyyy-MM-dd"
            row["date"] = .string(format.string(from: date))
            format.dateFormat = "HH:mm"
            row["time"] = .string(format.string(from: date))
            row["timeZone"] = .string(zone)
            let update = CJ.object(["action": .string("commit"), "collection": .string("events")])
            let input = CJ.object(["revision": .int(data.revision), "records": .array([.object(row)])])
            _ = try data.perform(update, input: input, effects: ["update"], installation: installation)
            state.components.datasets[dataset] = data
            state.revise()
        }
    }

    private func enableMeetingClaims(_ f: HomeLinksTests.Fixture, for device: UUID) async throws {
        _ = try await f.service.linkHomeEvent(.init(target: f.target, change: .link(f.selected.source)), device: f.owner)
        var consent = HomeAgentAction(workspaceID: f.target.workspace, action: .settings)
        consent.settings = try await f.service.homeSnapshot(device).settings
        consent.settings?.notifications = true
        _ = try await f.service.homeAction(consent, device: device)
    }

    @Test(arguments: [false, true], [false, true])
    func nextMeetingClaimUsesTheLastKnownWindow(_ opened: Bool, _ narrower: Bool) async throws {
        let f = try await HomeLinksTests.Fixture()
        defer { f.approval.base.cleanup() }
        try await enableMeetingClaims(f, for: f.peer)
        let minute = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970 / 60) * 60)
        let initial = minute.addingTimeInterval(narrower ? 480 : 120)
        try await moveEvent(f, on: f.service, to: initial, zone: "UTC")
        let first = try #require(try await f.service.homeSnapshot(f.owner).items.first)
        try #require(first.kind == .meeting && first.eventDate == initial)
        #expect((first.expiresWithApproval == true) == narrower)
        if opened {
            let open = HomeAgentAction(workspaceID: f.target.workspace, action: .open, item: first)
            _ = try await f.service.homeAction(open, device: f.owner)
        }
        #expect(try await f.service.homeSnapshot(f.peer).items.first?.isRead == opened)

        let moved = minute.addingTimeInterval(240)
        try await moveEvent(f, on: f.service, to: moved, zone: "UTC")
        let next = try #require(try await f.service.homeSnapshot(f.peer).items.first)
        try #require(next.kind == .meeting && next.eventDate == moved)
        #expect(next.expiresWithApproval != true)
        #expect(next.id == first.id && next.version != first.version && !next.isRead)
        #expect(next.previousEventDate == first.previousEventDate)
        let oldDeadline = try #require(first.expiresAt)
        let newDeadline = try #require(next.expiresAt)
        #expect((newDeadline < oldDeadline) == narrower)
        let mayInterrupt = !opened || narrower
        #expect(next.eligible == mayInterrupt)
        let claim = HomeAgentAction(workspaceID: f.target.workspace, action: .claim, item: next)
        #expect(try await f.service.homeClaim(claim, device: f.peer).granted == mayInterrupt)
        #expect(await f.service.store.snapshot().homeAgent?.claims.count == (mayInterrupt ? 1 : 0))
    }

    @Test(arguments: [false, true])
    func approvalCanOutliveAHomeReminder(_ grantEndsFirst: Bool) async throws {
        let f = try await HomeLinksTests.Fixture()
        defer { f.approval.base.cleanup() }
        let first = try #require(try await f.service.homeSnapshot(f.owner).items.first)
        try #require(first.kind == .approval && first.expiresWithApproval == true)
        let minute = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970 / 60) * 60)
        let cutoff = minute.addingTimeInterval(120)
        if grantEndsFirst {
            try await f.service.store.update { state in
                var grant = try #require(state.components.settings[f.binding]?.objectValue)
                grant["expires"] = .int(Int(cutoff.timeIntervalSince1970))
                state.components.settings[f.binding] = .object(grant)
                state.revise()
            }
        }
        let review = try await f.service.operationDetails(f.target.task, device: f.owner)
        let target = try #require(review.homeEvent)
        let page = try await f.service.homeEvents(.init(target: target, query: "Presentation"), device: f.owner)
        let selected = try #require(page.events.first { $0.startsAt == f.selected.startsAt })
        _ = try await f.service.linkHomeEvent(.init(target: target, change: .link(selected.source)), device: f.owner)
        let start = grantEndsFirst ? minute.addingTimeInterval(240) : cutoff
        try await moveEvent(f, on: f.service, to: start, zone: "UTC")
        let item = try #require(try await f.service.homeSnapshot(f.owner).items.first)
        #expect(item.kind == .meeting && item.eventDate == start && item.expiresAt == cutoff)
        #expect(item.expiresWithApproval != true)
        let later = try await f.service.homeSnapshot(f.peer, now: cutoff.addingTimeInterval(1))
        let remaining = try #require(later.items.first)
        #expect(remaining.kind == .approval && remaining.receiptID == first.receiptID)
        #expect(remaining.expiresAt == first.expiresAt && remaining.expiresWithApproval == true)
    }

    @Test func unreadMovesAndRestartKeepTheAcknowledgedWindow() async throws {
        let f = try await HomeLinksTests.Fixture()
        defer { f.approval.base.cleanup() }
        try await enableMeetingClaims(f, for: f.owner)
        let minute = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970 / 60) * 60)
        try await moveEvent(f, on: f.service, to: minute.addingTimeInterval(180), zone: "UTC")
        let first = try #require(try await f.service.homeSnapshot(f.peer).items.first)
        let read = HomeAgentAction(workspaceID: f.target.workspace, action: .read, item: first)
        _ = try await f.service.homeAction(read, device: f.peer)
        #expect(try await f.service.homeSnapshot(f.owner).items.first?.isRead == true)

        var previous = first
        for offset: TimeInterval in [240, 420, 180] {
            let date = minute.addingTimeInterval(offset)
            try await moveEvent(f, on: f.service, to: date, zone: "UTC")
            let moved = try #require(try await f.service.homeSnapshot(f.owner).items.first)
            #expect(moved.kind == .meeting && moved.eventDate == date)
            #expect(moved.version != previous.version && !moved.isRead && !moved.eligible)
            previous = moved
        }
        let restored = try await AidesService(host: f.service.host)
        let current = try #require(try await restored.homeSnapshot(f.owner).items.first)
        #expect(current.version == previous.version && !current.eligible)
        let claim = HomeAgentAction(workspaceID: f.target.workspace, action: .claim, item: current)
        #expect(try await !restored.homeClaim(claim, device: f.owner).granted)
        try await moveEvent(f, on: restored, to: minute.addingTimeInterval(120), zone: "UTC")
        let urgent = try #require(try await restored.homeSnapshot(f.owner).items.first)
        #expect(urgent.eligible)
        let earlier = HomeAgentAction(workspaceID: f.target.workspace, action: .claim, item: urgent)
        #expect(try await restored.homeClaim(earlier, device: f.owner).granted)
    }

    @Test func readingOnlyTheApprovalCannotAcknowledgeAPrivateCalendarChange() async throws {
        let f = try await HomeLinksTests.Fixture(localOnly: true)
        defer { f.approval.base.cleanup() }
        try await enableMeetingClaims(f, for: f.owner)
        let minute = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970 / 60) * 60)
        try await moveEvent(f, on: f.service, to: minute.addingTimeInterval(120), zone: "UTC")
        let approval = try #require(try await f.service.homeSnapshot(f.peer).items.first)
        try #require(approval.kind == .approval && approval.eventDate == nil)
        let open = HomeAgentAction(workspaceID: f.target.workspace, action: .open, item: approval)
        _ = try await f.service.homeAction(open, device: f.peer)
        try await moveEvent(f, on: f.service, to: minute.addingTimeInterval(240), zone: "UTC")
        let visible = try #require(try await f.service.homeSnapshot(f.owner).items.first)
        try #require(visible.kind == .meeting && visible.eligible)
        _ = try await f.service.homeAction(.init(workspaceID: f.target.workspace, action: .read, item: visible),
                                           device: f.owner)
        try await moveEvent(f, on: f.service, to: minute.addingTimeInterval(420), zone: "UTC")
        let delayed = try #require(try await f.service.homeSnapshot(f.owner).items.first)
        #expect(!delayed.eligible)
        try await f.service.store.update { state in
            state.components.settings[f.binding] = nil
            state.revise()
        }
        #expect(await f.service.store.snapshot().homeEventLinks == nil)
        #expect(try await f.service.homeSnapshot(f.owner).items.first?.kind == .approval)
        let stale = HomeAgentAction(workspaceID: f.target.workspace, action: .claim, item: delayed)
        await #expect(throws: (any Error).self) { _ = try await f.service.homeClaim(stale, device: f.owner) }
    }

    @Test(arguments: [false, true])
    func sharedQuotaSurvivesRestartRaceAndLateWake(_ daily: Bool) async throws {
        let f = try await HomeLinksTests.Fixture()
        defer { f.approval.base.cleanup() }
        let link = HomeEventChange(target: f.target, change: .link(f.selected.source))
        _ = try await f.service.linkHomeEvent(link, device: f.owner)
        for device in [f.owner, f.peer] {
            var consent = HomeAgentAction(workspaceID: f.target.workspace, action: .settings)
            consent.settings = try await f.service.homeSnapshot(device).settings
            consent.settings?.notifications = true
            _ = try await f.service.homeAction(consent, device: device)
        }

        // A real approval expires in five minutes. Only older, already retired
        // deliveries are seeded. The upcoming deadline and new claim are live.
        let minute = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970 / 60) * 60)
        let edge = minute.addingTimeInterval(180.75)
        let event = minute.addingTimeInterval(1800)
        try await moveEvent(f, on: f.service, to: event, zone: "Pacific/Kiritimati")
        // In the daily case, the half-hour restriction expires 30 seconds
        // earlier. That cannot release a slot or justify a separate wake.
        let ages: [TimeInterval] = daily ? [86_400, 5_400, 1_830] : [1_800]
        let history = ages.map { edge.addingTimeInterval(-$0) }
        try await f.service.store.update { state in
            state.homeAgent?.claims = history
            state.revise()
        }
        let committed = await f.service.store.snapshot()
        #expect(committed.homeAgent?.nextCheck == edge)
        let service = try await AidesService(host: f.service.host)
        let restored = await service.store.snapshot()
        #expect(restored.homeAgent?.claims == history)
        #expect(restored.homeAgent?.nextCheck == edge)

        let before = edge.addingTimeInterval(-0.001)
        let snapshot = try await service.homeSnapshot(f.owner, now: before)
        let item = try #require(snapshot.items.first)
        try #require(item.kind == .meeting && item.eventDate == event)
        #expect(!item.eligible)
        let claim = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .claim, item: item)
        try await service.homeTick(now: before)
        #expect(try await !service.homeClaim(claim, device: f.peer, now: before).granted)
        #expect(await service.store.snapshot().app.revision == restored.app.revision)

        try await service.homeTick(now: edge)
        let awake = await service.store.snapshot()
        #expect(awake.app.revision == restored.app.revision + 1)
        #expect(try awake.homeSnapshot(for: f.peer, now: edge).items.first?.eligible == true)
        #expect(try awake.homeSnapshot(for: f.owner, now: edge).items.first?.eligible == true)
        async let first = service.homeClaim(claim, device: f.owner, now: edge)
        async let second = service.homeClaim(claim, device: f.peer, now: edge)
        let winners = try await (first, second)
        try #require(winners.0.granted != winners.1.granted)
        let winner = winners.0.granted ? f.owner : f.peer
        let other = winners.0.granted ? f.peer : f.owner
        let claimed = await service.store.snapshot()
        let receipt = try #require(claimed.homeAgent?.entries[item.version])
        #expect(receipt.delivery == .claimed && receipt.deliveredTo == winner)
        let expected = Array(history.dropFirst(daily ? 1 : 0)) + [edge]
        #expect(claimed.homeAgent?.claims == expected)

        // A successful platform submission is still just a claim. Only
        // the claiming device can confirm its observed delivery or error.
        let echo = try await service.homeSnapshot(winner, now: edge)
        let selected = try #require(echo.items.first { $0.version == item.version })
        #expect(selected.notificationClaimedHere && !selected.isRead && !selected.eligible)
        let report = HomeAgentAction(workspaceID: echo.workspaceID, action: daily ? .delivered : .failed, item: selected)
        let wire = try AppJSON.decoder().decode(HomeAgentAction.self, from: AppJSON.encoder().encode(report))
        await #expect(throws: (any Error).self) {
            _ = try await service.homeAction(wire, device: other, now: edge)
        }
        #expect(await service.store.snapshot().app.revision == claimed.app.revision)
        let response = try await service.homeAction(wire, device: winner, now: edge)
        #expect(response.items.contains { $0.version == item.version && !$0.isRead && !$0.eligible })
        let disk = try await AidesService(host: service.host)
        let persisted = await disk.store.snapshot()
        let accepted = try #require(persisted.homeAgent?.entries[item.version])
        #expect(accepted.delivery == (daily ? .delivered : .failed))
        #expect(!accepted.dismissed && !accepted.read && accepted.deliveredTo == winner)
        #expect(persisted.homeAgent?.claims == expected)
        #expect(try persisted.homeSnapshot(for: other, now: edge).items.contains {
            $0.version == item.version && !$0.isRead && !$0.eligible && !$0.notificationClaimedHere
        })
        await #expect(throws: (any Error).self) {
            _ = try await service.homeAction(wire, device: winner, now: edge)
        }

        // Another actionable version with another civil time zone still shares
        // the same budget. The previous version's delivery marker cannot help.
        let advanced = minute.addingTimeInterval(1200)
        try await moveEvent(f, on: service, to: advanced, zone: "Pacific/Honolulu")
        let next = try await service.homeSnapshot(other, now: edge.addingTimeInterval(1))
        let changed = try #require(next.items.first)
        try #require(changed.kind == .meeting && changed.eventDate == advanced && changed.version != item.version)
        #expect(!changed.eligible)
        let revision = await service.store.snapshot().app.revision
        await #expect(throws: (any Error).self) {
            _ = try await service.homeAction(wire, device: winner, now: edge.addingTimeInterval(1))
        }
        #expect(await service.store.snapshot().app.revision == revision)
        let retry = HomeAgentAction(workspaceID: next.workspaceID, action: .claim, item: changed)
        #expect(try await !service.homeClaim(retry, device: other, now: edge.addingTimeInterval(1)).granted)

        // Simulate a sleeping host missing both the quota and source deadlines.
        // Waking up must not dispatch a stale approval or keep a timer alive.
        let wake = edge.addingTimeInterval(86_401)
        try await service.homeTick(now: wake)
        let late = await service.store.snapshot()
        #expect(late.homeAgent?.claims.isEmpty == true && late.homeAgent?.nextCheck == nil)
        #expect(try late.homeSnapshot(for: winner, now: wake).items.isEmpty)
        await #expect(throws: (any Error).self) {
            _ = try await service.homeClaim(retry, device: other, now: wake)
        }
        #expect(await service.store.snapshot().app.revision == late.app.revision)
    }

    @Test func daylightSavingChangesNeverResetOrExtendRollingLimits() throws {
        let format = ISO8601DateFormatter()
        let owner = UUID(), peer = UUID()
        var ledger = HomeAgentLedger(workspace: UUID())
        ledger.devices = [owner, peer]
        for (source, halfHour, day) in [
            ("2030-03-10T01:45:00-08:00", "2030-03-10T03:15:00-07:00", "2030-03-11T02:45:00-07:00"),
            ("2030-11-03T01:45:00-07:00", "2030-11-03T01:15:00-08:00", "2030-11-04T00:45:00-08:00")
        ] {
            let start = try #require(format.date(from: source))
            for end in [halfHour, day] {
                let edge = try #require(format.date(from: end))
                ledger.claims = end == day
                    ? [start, start.addingTimeInterval(1800), start.addingTimeInterval(3600)] : [start]
                let event = HomeCandidate(id: "event", version: "new", kind: .meeting,
                    eventDate: edge.addingTimeInterval(60), previousEventDate: edge.addingTimeInterval(600))
                ledger.entries[event.version] = .init()
                #expect(!ledger.eligible(event, for: peer, now: edge.addingTimeInterval(-0.001)))
                #expect(ledger.eligible(event, for: owner, now: edge))
                #expect(!ledger.eligible(event, for: peer, now: edge.addingTimeInterval(60)))
            }
        }
    }

    @Test func earlierWorkspaceClaimDatesStillCount() throws {
        let original = HomeAgentLedger(workspace: UUID())
        let data = try AppJSON.encoder().encode(original)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["claims"] = ["2030-03-10T09:45:00Z"]
        let saved = try JSONSerialization.data(withJSONObject: fields)
        let restored = try AppJSON.decoder().decode(HomeAgentLedger.self, from: saved)
        let time = try #require(ISO8601DateFormatter().date(from: "2030-03-10T09:45:00Z"))
        #expect(restored.claims == [time])
    }
}
