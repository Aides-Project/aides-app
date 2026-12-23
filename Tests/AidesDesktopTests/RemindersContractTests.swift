import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ReminderFixture: Sendable {
    let workspace = UUID(), target = UUID(), area = UUID(), binding = UUID(), generation = UUID(), installation = UUID()
    let local = SystemReminderList(sourceID: "local", listID: "l1", source: "Local", title: "Tasks", writable: true)
    let cloud = SystemReminderList(sourceID: "cloud", listID: "l2", source: "iCloud", title: "Tasks", writable: true)

    func call(_ operation: String, _ input: [String: ComponentJSON] = [:], resource: String = "",
              approved: Bool = true, generation: UUID? = nil) -> AppleInvocation {
        let mutation = !["list", "get", "selectSource"].contains(operation)
        return .init(workspace: workspace, origin: UUID(), host: UUID(), approver: approved && mutation ? UUID() : nil,
                     target: target, area: area, project: UUID(), component: "reminders", installation: installation,
                     binding: binding, generation: generation ?? self.generation, resource: resource, profile: "apple.reminders",
                     operation: operation, input: .object(input), mutation: mutation, authorization: operation == "selectSource")
    }
}

struct RemindersContractTests {
    let fixture = ReminderFixture()

    @Test func scopedReferencesAndRedaction() throws {
        let list = fixture.local
        let grant = fixture.call("selectSource")
        let resource = list.resource(grant)
        #expect(fixture.cloud.resource(grant) != resource)
        #expect(list.resource(fixture.call("list", generation: UUID())) != resource)
        let call = fixture.call("list", resource: resource)
        #expect(list.resource(call) == resource)
        let item = SystemReminderRecord(nativeID: "eventkit-id", values: .init(title: "Test"))
        let row = try item.projection(call, in: list)
        #expect(row["id"]?.stringValue?.count == 64)
        #expect(row["revision"]?.stringValue?.count == 64)
        #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("eventkit-id"))
    }

    @Test func calendarSemantics() throws {
        let pure = try #require(try SystemReminderDue(date: "2028-02-29").components())
        #expect(pure.hour == nil && pure.minute == nil && pure.second == nil && pure.timeZone == nil)
        #expect(pure.calendar?.identifier == .gregorian)
        let time = try #require(try SystemReminderDue(date: "2028-02-29", time: "16:40", zone: "Asia/Shanghai").components())
        #expect(time.date?.ISO8601Format() == "2028-02-29T08:40:00Z")
        for bad in [
            SystemReminderDue(date: "2027-02-29"),
            .init(date: "2026-11-01", time: "01:30", zone: "America/New_York"),
            .init(date: "2026-03-08", time: "02:30", zone: "America/New_York"),
            .init(date: "2027-02-01", time: "10:00"),
            .init(date: "2027-02-01", time: "24:30", zone: "UTC"),
            .init(date: "2027-02-01", time: "10:00", zone: "PST")
        ] {
            #expect(throws: AppleFailure.invalid) { try bad.components() }
        }
    }

    @Test func rejectsUnapprovedOrUntypedRequests() throws {
        #expect(throws: AppleFailure.unauthorized) {
            try SystemReminderInput(fixture.call("create", ["title": .string("test")], approved: false))
        }
        for fields: [String: ComponentJSON] in [
            ["status": .bool(false)], ["offset": .number(-1)], ["limit": .number(101)],
            ["search": .number(1)], ["status": .string("cancelled")], ["list": .string("a")]
        ] {
            #expect(throws: AppleFailure.invalid) { try SystemReminderInput(fixture.call("list", fields)) }
        }
        for extra: [String: ComponentJSON] in [
            ["frequency": .string("weekly")], ["priority": .number(10)], ["priority": .number(1.5)],
            ["minutesBefore": .number(1)], ["alarm": .string("2027-03-21T12:00:00")],
            ["alarm": .string("2027-02-30T11:10:00Z")], ["frequency": .string("always")],
            ["title": .string("   ")], ["time": .string("13:00")], ["id": .string("l1")]
        ] {
            let fields = ["title": ComponentJSON.string("Test")].merging(extra) { _, new in new }
            #expect(throws: AppleFailure.invalid) {
                try SystemReminderInput(fixture.call("create", fields)).editing(nil)
            }
        }
    }

    @Test func changesRespectRevisionAndComplexRules() throws {
        let list = fixture.local
        let item = SystemReminderRecord(nativeID: "a", values: .init(title: "Task"), complex: true)
        let call = fixture.call("get")
        let target: [String: ComponentJSON] = [
            "id": .string(list.handle(call, item.nativeID)), "revision": .string(try list.revision(call, item)),
            "expectedTitle": .string("Task")
        ]
        let edit = try SystemReminderInput(fixture.call("update", target.merging(["date": .string("")]) { $1 }))
        try edit.verify(item, in: list)
        #expect(throws: AppleFailure.unsupported) { try edit.editing(item) }
        var changed = item
        changed.modified = Date()
        #expect(throws: AppleFailure.conflict) { try edit.verify(changed, in: list) }
    }
}
