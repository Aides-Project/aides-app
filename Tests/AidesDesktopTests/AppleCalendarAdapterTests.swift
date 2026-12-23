import Foundation
import Testing
import AidesCore
@testable import AidesDesktop

@MainActor
private final class SyntheticCalendarPicker: CalendarSourcePicker {
    var options = [String]()
    var virtual = false
    var cancelled = false
    var duringSelection: () -> Void = {}
    func choose(_ options: [String], writeOnly: Bool, expires: Date) async throws -> Int {
        self.options = options
        virtual = writeOnly
        duringSelection()
        if cancelled { throw AppleFailure.cancelled }
        return 0
    }
    func cancel() { cancelled = true }
}

@MainActor
struct AppleCalendarAdapterTests {
    private let picker = SyntheticCalendarPicker()

    func selection(_ db: SyntheticCalendars, _ actions: [String], expires: Date = .now.addingTimeInterval(60)) -> AppleSourceRequest {
        let call = db.fixture.call("selectSource", ["actions": .array(actions.map(ComponentJSON.string))])
        return AppleSourceRequest(invocation: call, actions: actions, expires: expires, validate: {})
    }

    @Test func probeDoesNotAuthorizeAndOnlySelectionMayUpgrade() async throws {
        let db = SyntheticCalendars(.notDetermined)
        let adapter = AppleCalendarAdapter(provider: db, picker: picker)
        let status = await adapter.status()
        #expect(status.access == .notDetermined && status.operations == EventCalendar.operations)
        await #expect(throws: AppleFailure.unauthorized) {
            try await adapter.execute(db.request("create", db.fixture.create))
        }
        #expect(db.state.withLock { $0.prompts.isEmpty && $0.lists == 0 })
        let write = try await adapter.selectSource(selection(db, ["create"]))
        #expect(picker.virtual && db.state.withLock { $0.prompts == [true] && $0.lists == 0 })
        let result = try await adapter.execute(db.request("create", db.fixture.create, resource: write.resourceID))
        #expect(result["readBack"] == .bool(false))
        let read = try await adapter.selectSource(selection(db, ["list", "get"]))
        #expect(!picker.virtual && read.label.contains("Team") && read.label.contains("Example"))
        #expect(db.state.withLock { $0.prompts == [true, false] })
        await #expect(throws: AppleFailure.unauthorized) {
            try await adapter.execute(db.request("create", db.fixture.create, resource: read.resourceID))
        }
    }

    @Test func deniedRestrictedAndExpiredDoNotPrompt() async throws {
        for access in [AppleAccess.denied, .restricted, .unavailable] {
            let db = SyntheticCalendars(access)
            let adapter = AppleCalendarAdapter(provider: db, picker: picker)
            await #expect(throws: AppleFailure.unauthorized) { try await adapter.selectSource(selection(db, ["list"])) }
            #expect(db.state.withLock { $0.prompts.isEmpty && $0.lists == 0 })
        }
        let db = SyntheticCalendars(.notDetermined)
        let adapter = AppleCalendarAdapter(provider: db, picker: picker)
        await #expect(throws: AppleFailure.timeout) {
            try await adapter.selectSource(selection(db, ["create"], expires: .distantPast))
        }
        await #expect(throws: AppleFailure.invalid) { try await adapter.selectSource(selection(db, ["delete"])) }
        #expect(db.state.withLock { $0.prompts.isEmpty })
    }

    @Test func staleOrCancelledPickerCannotGrant() async throws {
        let db = SyntheticCalendars()
        let adapter = AppleCalendarAdapter(provider: db, picker: picker)
        picker.duringSelection = { db.state.withLock { $0.sources.removeAll() } }
        await #expect(throws: AppleFailure.unavailable) { try await adapter.selectSource(selection(db, ["list"])) }
        db.state.withLock { $0.sources = [db.fixture.calendar] }
        picker.duringSelection = { adapter.disconnect() }
        await #expect(throws: AppleFailure.cancelled) { try await adapter.selectSource(selection(db, ["list"])) }
        picker.duringSelection = {}
    }

    @Test func lockedHeadlessOrReplayedCallsCannotCommit() async throws {
        let db = SyntheticCalendars()
        let adapter = AppleCalendarAdapter(provider: db, picker: picker)
        for session in [AppleSession.locked, .headless, .interactive] {
            let registry = AppleServiceRegistry([adapter], session: { session }, permits: { _, _ in true })
            let call = db.fixture.call("create", db.fixture.create, resource: db.grant)
            func run(_ target: UUID) async -> AppleResult {
                await registry.invoke(call, workspace: call.workspace, device: target,
                                      expires: .now.addingTimeInterval(30), lease: {})
            }
            #expect(await run(UUID()).failure == .unauthorized)
            let result = await run(call.target)
            if session == .interactive {
                #expect(result.value?["status"] == .string("verified"))
                #expect(await run(call.target).failure == .conflict)
            } else {
                #expect(result.failure == (session == .locked ? AppleFailure.locked : .headless))
                #expect(db.state.withLock { $0.commits.isEmpty && $0.lists == 0 && $0.reads == 0 })
            }
        }
        #expect(db.state.withLock { $0.commits == [false] })
    }

    @Test func duplicateAppearingDuringSelectionRequiresAnotherChoice() async throws {
        let db = SyntheticCalendars()
        let adapter = AppleCalendarAdapter(provider: db, picker: picker)
        let selected = db.fixture.calendar
        let replacement = EventCalendar(sourceID: "different-account", calendarID: "other-calendar",
            source: selected.source, title: selected.title, writable: true)
        picker.duringSelection = { db.state.withLock { $0.sources.append(replacement) } }
        await #expect(throws: AppleFailure.conflict) {
            try await adapter.selectSource(selection(db, ["list", "get", "create"]))
        }
        #expect(db.state.withLock { $0.reads == 0 && $0.commits.isEmpty })
        picker.duringSelection = {}
        db.state.withLock { $0.sources = [selected] }
        let grant = try await adapter.selectSource(selection(db, ["list"]))
        #expect(grant.resourceID == selected.reference(db.fixture.call("selectSource", [:]), actions: ["list"]))
    }

    @Test func readonlySourcesNeverReceiveWrites() async throws {
        let db = SyntheticCalendars()
        db.state.withLock { $0.sources = [
            EventCalendar(sourceID: "source", calendarID: "hidden", source: "Shared", title: "Team", writable: false)
        ] }
        let adapter = AppleCalendarAdapter(provider: db, picker: picker)
        await #expect(throws: AppleFailure.unavailable) { try await adapter.selectSource(selection(db, ["create"])) }
        let read = try await adapter.selectSource(selection(db, ["list"]))
        #expect(read.label.contains("Shared") && !read.resourceID.contains("hidden"))
        db.state.withLock { $0.sources.append(EventCalendar(sourceID: "new", calendarID: "other",
                                                           source: "Shared", title: "Team", writable: false)) }
        await #expect(throws: AppleFailure.conflict) { try await adapter.selectSource(selection(db, ["list"])) }
    }
}
