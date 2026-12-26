import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE02bMappingTests {
    static let record = CJ.object([
        "id":.string("Item1=="), "title":.string("Study optics"), "status":.string("waitingOnOthers"),
        "importance":.string("high"), "isReminderOn":.bool(true),
        "startDateTime":.object(["dateTime":.string("2027-02-20T09:00:00"),"timeZone":.string("China Standard Time")]),
        "dueDateTime":.object(["dateTime":.string("2027-02-21T09:00:00.0000000"),"timeZone":.string("Pacific Standard Time")]),
        "reminderDateTime":.object(["dateTime":.string("2027-02-20T09:45:00"),"timeZone":.string("UTC")]),
        "lastModifiedDateTime":.string("2027-02-18T11:22:33Z"),
        "recurrence":.object(["pattern":.object(["type":.string("daily")])])
    ])

    @Test func mapsProgressAndIndependentTimes() throws {
        let task = try GraphTask(Self.record)
        let point = try #require(ISO8601DateFormatter().date(from:"2027-02-21T17:00:00Z"))
        #expect(task.due?.instant == point)
        #expect(task.start?.instant == ISO8601DateFormatter().date(from:"2027-02-20T01:00:00Z"))
        #expect(try task.row(resource:"A",listVersion:"V",now:point,filter:"overdue") == nil)
        let row = try #require(try task.row(resource:"A",listVersion:"V",now:point.addingTimeInterval(1),filter:"overdue"))
        #expect(row["status"] == .string("waitingOnOthers"))
        #expect(row["repeating"] == .bool(true))
        #expect(row["reminderOn"] == .bool(true))
        #expect(row["importance"] == .string("high"))
        #expect(row["reminder"] == .string("2027-02-20T09:45:00 (UTC)"))
        #expect(try task.version("A") != task.version("B"))
        var copy = try #require(Self.record.objectValue)
        copy["dueDateTime"] = .null
        let other = try GraphTask(.object(copy))
        for filter in ["scheduled","undated"] {
            #expect(try other.row(resource:"A",listVersion:"V",now:point,filter:filter)?["deadline"] == .string(""))
        }
        copy["dueDateTime"] = .object(["dateTime":.string("2027-02-21T09:00:00"),"timeZone":.string("Unknown")])
        let unknown = try GraphTask(.object(copy))
        #expect(unknown.due?.instant == nil)
        #expect(throws:ComponentAdapterError.unavailable) {
            _ = try unknown.row(resource:"A",listVersion:"V",now:point,filter:"overdue")
        }
    }

    @Test func minimalPatchAndBadInputs() throws {
        let task = try GraphTask(Self.record)
        let patch = try GraphTask.changes(.object(["title":.string("Read optics"),"importance":.string("keep"),
            "status":.string("keep"),"reminderUTC":.string("")]), previous:task)
        #expect(patch == ["title":.string("Read optics")])
        #expect(throws:ComponentAdapterError.unknown) { try task.verify(patch) }
        let updated = try GraphTask.changes(.object(["title":.string(task.title),"reminderUTC":.string("2027-01-01T01:02:03")]),previous:task)
        #expect(updated["isReminderOn"] == .bool(true))
        #expect(updated["reminderDateTime"]?["timeZone"] == .string("UTC"))
        for time in ["2027-02-29T01:00:00","2027-01-01","2027-01-01T01:00:00Z","2027-01-01T31:00:00"] {
            #expect(throws:ComponentAdapterError.invalid) { _ = try GraphTaskTime.utc(time) }
        }
        for id in ["","../Inbox","a/b","A%2FB","A?other=1","A#1","*"] {
            #expect(throws:ComponentAdapterError.invalid) { _ = try GraphTask.identifier(id) }
        }
        #expect(throws:ComponentAdapterError.invalid) {
            _ = try GraphTask.changes(.object(["title":.string("T"),"status":.string("completed")]),previous:task)
        }
    }
}
