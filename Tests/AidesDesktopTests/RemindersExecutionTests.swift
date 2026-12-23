import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private actor TestReminderStore: SystemReminderStore {
    enum Fault { case staleAtCommit, lostReadback, alteredReadback, revokedAtFetch, extraRule, listRemoved }
    var permission = AppleAccess.notDetermined
    var selections: [SystemReminderList]
    var records = [String: [SystemReminderRecord]]()
    var grants = 0
    var submissions = 0
    var fault: Fault?

    init(_ fixture: ReminderFixture) {
        selections = [fixture.local, fixture.cloud]
    }

    func access() -> AppleAccess { permission }
    func revoke() { permission = .denied }
    func authorize() { grants += 1; permission = .authorized }
    func lists() -> [SystemReminderList] { selections }
    func replace(_ lists: [SystemReminderList]) { selections = lists }
    func fail(_ error: Fault) { fault = error }

    func fetch(in list: SystemReminderList, matching input: SystemReminderInput) -> [SystemReminderRecord] {
        if fault == .revokedAtFetch { revoke() }
        return records[list.listID] ?? []
    }

    func commit(_ change: SystemReminderChange, in list: SystemReminderList) throws -> String {
        guard permission == .authorized && selections.contains(list) else { throw AppleFailure.revoked }
        var rows = records[list.listID] ?? []
        if let before = change.before {
            guard let index = rows.firstIndex(of: before), fault != .staleAtCommit else { throw AppleFailure.conflict }
            rows.remove(at: index)
        }
        submissions += 1
        let id = change.before?.nativeID ?? UUID().uuidString
        if var row = change.after {
            row.nativeID = id
            row.modified = Date(timeIntervalSince1970: Double(submissions))
            rows.append(row)
        }
        records[list.listID] = rows
        return id
    }

    func readBack(_ nativeID: String, in list: SystemReminderList) throws -> SystemReminderRecord? {
        if fault == .lostReadback { throw AppleFailure.offline }
        var row = records[list.listID]?.first { $0.nativeID == nativeID }
        if fault == .alteredReadback { row?.values.title = "Different" }
        if fault == .extraRule { row?.complex = true }
        if fault == .listRemoved { selections.removeAll { $0 == list } }
        return row
    }
}

@MainActor
private final class TestReminderPicker: SystemReminderPicker {
    var labels = [String]()
    var selected = 1
    func choose(_ options: [String]) async throws -> Int { labels = options; return selected }
    func cancel() { selected = -1 }
}

@MainActor
struct RemindersExecutionTests {
    private let fixture: ReminderFixture
    private let store: TestReminderStore
    private let picker = TestReminderPicker()
    private let adapter: AppleRemindersAdapter

    init() {
        let fixture = ReminderFixture()
        self.fixture = fixture
        store = .init(fixture)
        adapter = .init(store: store, picker: picker)
    }

    private func choose() async throws -> AppleSourceSelection {
        try await adapter.selectSource(.init(invocation: fixture.call("selectSource"), actions: ["list", "create"],
                                             expires: .now.addingTimeInterval(10), validate: {}))
    }

    private func run(_ operation: String, _ fields: [String: ComponentJSON] = [:],
                     approved: Bool = true, generation: UUID? = nil,
                     check: @escaping @Sendable () async throws -> Void = {}) async throws -> ComponentJSON {
        let resource = fixture.cloud.resource(fixture.call("selectSource"))
        let call = fixture.call(operation, fields, resource: resource, approved: approved, generation: generation)
        return try await adapter.execute(.init(invocation: call, expires: .now.addingTimeInterval(10), validate: check))
    }

    private func target(_ result: ComponentJSON) throws -> [String: ComponentJSON] {
        let row = try #require(result["items"]?.arrayValue?.first)
        return ["id": try #require(row["id"]), "revision": try #require(row["revision"]),
                "expectedTitle": try #require(row["title"])]
    }

    @Test func permissionOnlyAtExplicitSelection() async throws {
        let probe = await adapter.status()
        #expect(probe.access == .notDetermined && probe.operations.count == 7)
        await #expect(throws: AppleFailure.unauthorized) { try await run("list") }
        #expect(await store.grants == 0)
        let selection = try await choose()
        #expect(picker.labels.count == 2)
        #expect(selection.label.hasPrefix("iCloud · Tasks"))
        #expect(selection.resourceID == fixture.cloud.resource(fixture.call("list")))
        #expect(await store.grants == 1)
        picker.selected = -1
        await #expect(throws: AppleFailure.cancelled) { try await choose() }
        await store.revoke()
        await #expect(throws: AppleFailure.unauthorized) { try await choose() }
        #expect(await store.grants == 1)
    }

    @Test func titleOnlyHandoffCannotInheritAnAlarmOrReplay() async throws {
        let registry = AppleServiceRegistry([adapter], session: { .interactive }, permits: { _, _ in true })
        let grant = fixture.call("selectSource", ["actions": .array([.string("create")])])
        let selection = await registry.invoke(grant, workspace: fixture.workspace, device: fixture.target,
                                              expires: .now.addingTimeInterval(10), lease: {})
        let list = try #require(selection.value?["resourceID"]?.stringValue)
        #expect(list == fixture.cloud.resource(grant))
        let create = fixture.call("create", ["title": .string("Follow up")], resource: list)
        func execute(_ target: UUID) async -> AppleResult {
            await registry.invoke(create, workspace: fixture.workspace, device: target,
                                  expires: .now.addingTimeInterval(10), lease: {})
        }
        #expect(await execute(UUID()).failure == .unauthorized)
        let result = await execute(fixture.target)
        #expect(result.value?["notificationOwner"] == .string("system"))
        let row = try #require(result.value?["items"]?.arrayValue?.first)
        for field in ["date", "time", "zone", "alarm"] {
            #expect(row[field] == .string(""))
        }
        #expect(row["minutesBefore"] == .number(-1))
        #expect(row["frequency"] == .string("none"))
        #expect(await execute(fixture.target).failure == .conflict)
        #expect(await store.submissions == 1)
        let records = await store.records
        #expect(records[fixture.local.listID] == nil)
        let item = try #require(records[fixture.cloud.listID]?.first)
        #expect(item.values.makeAlarms() == nil)
        #expect(try item.values.makeRules() == nil)
    }

    @Test func lockedAndHeadlessRegistryCannotPromptOrDispatch() async throws {
        for session in [AppleSession.locked, .headless] {
            let registry = AppleServiceRegistry([adapter], session: { session }, permits: { _, _ in true })
            let call = fixture.call("selectSource", ["actions": .array([.string("create")])])
            let result = await registry.invoke(call, workspace: fixture.workspace, device: fixture.target,
                                               expires: .now.addingTimeInterval(10), lease: {})
            #expect(result.failure == (session == .locked ? .locked : .headless))
            #expect(await store.grants == 0)
            #expect(picker.labels.isEmpty)
        }
        _ = try await choose()
        for session in [AppleSession.locked, .headless] {
            let registry = AppleServiceRegistry([adapter], session: { session }, permits: { _, _ in true })
            let call = fixture.call("create", ["title": .string("Follow up")],
                                    resource: fixture.cloud.resource(fixture.call("selectSource")))
            let result = await registry.invoke(call, workspace: fixture.workspace, device: fixture.target,
                                               expires: .now.addingTimeInterval(10), lease: {})
            #expect(result.failure == (session == .locked ? .locked : .headless))
        }
        #expect(await store.submissions == 0)
        #expect(await store.grants == 1)
    }

    @Test func lifecycleAndSingleNotificationOwner() async throws {
        _ = try await choose()
        let created = try await run("create", [
            "title": .string("Review"), "date": .string("2027-03-01"), "time": .string("16:30"),
            "zone": .string("Asia/Shanghai"), "frequency": .string("weekly"), "interval": .number(2),
            "priority": .number(1), "minutesBefore": .number(15)
        ])
        #expect(created["source"] == .string("apple.reminders"))
        #expect(created["notificationOwner"] == .string("system"))
        #expect(created.objectValue?.count == 3)
        let original = try target(created)
        let loaded = try await run("get", ["id": try #require(original["id"])])
        #expect(loaded == created)
        let edited = try await run("update", original.merging(["title": .string("Meeting")]) { $1 })
        let row = try #require(edited["items"]?.arrayValue?.first)
        #expect(row["frequency"] == .string("weekly"))
        #expect(row["minutesBefore"] == .number(15))
        #expect(row["interval"] == .number(2))
        #expect(row["priority"] == .number(1))
        #expect(row["simple"] == .bool(true) && row["complex"] == .bool(false))
        #expect(row["pending"] == .bool(true) && row["done"] == .bool(false))
        await #expect(throws: AppleFailure.conflict) { try await run("complete", original) }
        let done = try await run("complete", target(edited))
        #expect(done["items"]?.arrayValue?.first?["status"] == .string("done"))
        #expect(done["items"]?.arrayValue?.first?["done"] == .bool(true))
        let pending = try await run("list")
        #expect(pending["items"] == .array([]))
        let completed = try await run("list", ["status": .string("done"), "search": .string("meet")])
        #expect(completed == done)
        let opened = try await run("reopen", target(done))
        #expect(opened["items"]?.arrayValue?.first?["status"] == .string("pending"))
        let deleted = try await run("delete", target(opened))
        #expect(deleted["deleted"] == .bool(true))
        #expect(await store.submissions == 5)
        #expect(await store.records[fixture.local.listID] == nil)
        #expect(await store.records[fixture.cloud.listID]?.isEmpty == true)
    }

    @Test func noTimeDateAbsoluteAlarmAndPaging() async throws {
        _ = try await choose()
        _ = try await run("create", ["title": .string("No date")])
        let second = try await run("create", ["title": .string("Date only"), "date": .string("2028-02-29"),
                                              "alarm": .string("2028-02-29T09:00:00+08:00")])
        let row = try #require(second["items"]?.arrayValue?.first)
        #expect(row["time"] == .string("") && row["zone"] == .string(""))
        #expect(row["alarm"] == .string("2028-02-29T01:00:00Z"))
        let page = try await run("list", ["limit": .number(1), "search": .string("")])
        #expect(page["next"] == .number(1) && page["items"]?.arrayValue?.first == row)
        let last = try await run("list", ["offset": .number(1)])
        #expect(last["next"] == nil && last["items"]?.arrayValue?.first?["title"] == .string("No date"))
    }

    @Test func invalidGrantsAndUnavailableLists() async throws {
        _ = try await choose()
        let draft: [String: ComponentJSON] = ["title": .string("Task")]
        await #expect(throws: AppleFailure.unauthorized) { try await run("create", draft, approved: false) }
        await #expect(throws: AppleFailure.revoked) { try await run("create", draft, generation: UUID()) }
        await #expect(throws: AppleFailure.locked) { try await run("create", draft, check: { throw AppleFailure.locked }) }
        let cloud = fixture.cloud
        let readonly = SystemReminderList(sourceID: cloud.sourceID, listID: cloud.listID, source: cloud.source,
                                          title: cloud.title, writable: false)
        await store.replace([fixture.local, readonly])
        await #expect(throws: AppleFailure.revoked) { try await run("create", draft) }
        await store.replace([fixture.local])
        await #expect(throws: AppleFailure.revoked) { try await run("list") }
        #expect(await store.submissions == 0)
    }

    @Test func revokedReadAndStaleMutation() async throws {
        _ = try await choose()
        let item = try await run("create", ["title": .string("Task")])
        await store.fail(.staleAtCommit)
        await #expect(throws: AppleFailure.conflict) { try await run("delete", target(item)) }
        await store.fail(.revokedAtFetch)
        await #expect(throws: AppleFailure.revoked) { try await run("list") }
        #expect(await store.submissions == 1)
    }

    @Test func uncertainSubmissionsAreNeverRetried() async throws {
        _ = try await choose()
        await store.fail(.lostReadback)
        await #expect(throws: AppleFailure.unknown) { try await run("create", ["title": .string("One")]) }
        #expect(await store.submissions == 1)
        await store.fail(.alteredReadback)
        await #expect(throws: AppleFailure.unknown) { try await run("create", ["title": .string("Two")]) }
        #expect(await store.submissions == 2)
    }

    @Test func unexpectedRuleAndDisappearingListCannotVerifyAWrite() async throws {
        _ = try await choose()
        let draft: [String: ComponentJSON] = [
            "title": .string("Repeat"), "date": .string("2028-02-29"), "frequency": .string("weekly")
        ]
        // For example, the store returned an end condition on what should
        // have been an unbounded weekly series. All simple fields still match.
        await store.fail(.extraRule)
        await #expect(throws: AppleFailure.unknown) { try await run("create", draft) }
        await store.fail(.listRemoved)
        await #expect(throws: AppleFailure.unknown) { try await run("create", draft) }
        #expect(await store.submissions == 2)
        #expect(await store.records[fixture.local.listID] == nil)
    }

    @Test func duplicateTitlesAndPreviewMismatch() async throws {
        _ = try await choose()
        let first = try await run("create", ["title": .string("Same")])
        let second = try await run("create", ["title": .string("Same")])
        let original = try target(first)
        var mixed = try target(second)
        #expect(original["id"] != mixed["id"])
        mixed["revision"] = original["revision"]
        await #expect(throws: AppleFailure.conflict) { try await run("delete", mixed) }
        var misleading = original
        misleading["expectedTitle"] = .string("Other")
        await #expect(throws: AppleFailure.conflict) { try await run("delete", misleading) }
        _ = try await run("delete", original)
        let remaining = try await run("list")
        #expect(remaining == second)
        #expect(await store.submissions == 3)
    }

    @Test func cancelledAndExpiredBeforeSubmission() async throws {
        _ = try await choose()
        let draft: [String: ComponentJSON] = ["title": .string("Task")]
        let resource = fixture.cloud.resource(fixture.call("selectSource"))
        let call = fixture.call("create", draft, resource: resource)
        let expired = AppleServiceRequest(invocation: call, expires: .distantPast, validate: {})
        await #expect(throws: AppleFailure.timeout) { try await adapter.execute(expired) }
        let result = Task {
            try await run("create", draft, check: { withUnsafeCurrentTask { $0?.cancel() } })
        }
        await #expect(throws: CancellationError.self) { try await result.value }
        #expect(await store.submissions == 0)
    }

    @Test func revokedImmediatelyBeforeOrAfterCommit() async throws {
        actor Lease {
            var count = 0
            func validate() throws {
                count += 1
                if count == 2 { throw AppleFailure.revoked }
            }
        }
        _ = try await choose()
        let lease = Lease()
        let draft: [String: ComponentJSON] = ["title": .string("Task")]
        await #expect(throws: AppleFailure.revoked) {
            try await run("create", draft, check: { try await lease.validate() })
        }
        #expect(await store.submissions == 0)
        let sink = store
        await #expect(throws: AppleFailure.unknown) {
            try await run("create", draft, check: {
                if await sink.submissions > 0 { throw AppleFailure.revoked }
            })
        }
        #expect(await store.submissions == 1)
    }

    @Test func nativeFormClearsScheduleWithoutLocalCopy() async throws {
        _ = try await choose()
        let original = try await run("create", [
            "title": .string("Plan"), "date": .string("2027-05-09"), "time": .string("09:00"),
            "zone": .string("Europe/London"), "priority": .number(5), "alarm": .string(""),
            "minutesBefore": .number(20), "frequency": .string("monthly"), "interval": .number(1)
        ])
        let cleared = try await run("update", target(original).merging([
            "date": .string(""), "time": .string(""), "zone": .string(""), "alarm": .string(""),
            "minutesBefore": .number(-1), "frequency": .string("none"), "interval": .number(1)
        ]) { $1 })
        let row = try #require(cleared["items"]?.arrayValue?.first)
        #expect(row["date"] == .string("") && row["alarm"] == .string(""))
        #expect(row["minutesBefore"] == .number(-1) && row["frequency"] == .string("none"))
        #expect(row["priority"] == .number(5) && row["title"] == .string("Plan"))
        #expect(await store.records.count == 1)
    }
}
