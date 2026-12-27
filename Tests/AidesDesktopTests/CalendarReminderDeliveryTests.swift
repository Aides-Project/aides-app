import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct CalendarReminderDeliveryTests {
    typealias J = ComponentJSON

    @MainActor
    private final class Fixture {
        let calendar = SyntheticCalendars()
        let reminder = ReminderFixture()
        var client: ComponentClient!
        var catalog = J.null, source = J.null, detail = J.null, create = J.null
        var invocations = [J]()
        var online = true
        var corruptReadBack = false
        var target: UUID
        var requests = [J]()
        var written = [SystemReminderValues]()

        init() { target = reminder.target }

        func setup() async throws {
            let area = J.string(calendar.fixture.area.uuidString)
            var packages = [J](), bindings = [J]()
            for (name, connector, entry, operation, device) in [
                ("calendar", "applecalendar", "systemcalendar", "get", calendar.fixture.target),
                ("reminders", "apple-reminders", "apple-reminders", "create", target)
            ] {
                let read = operation == "get"
                let profile = "apple." + name
                let package = J.string(UUID().uuidString), link = J.string(UUID().uuidString)
                let actions = J.array([.string(operation)])
                var manifest = J.object(["id": .string(name), "views": .array([.object([
                    "id": .string(entry), "requires": .array([.string("connector:" + connector)])])])])
                let schema = J.object(["type": .string("object"), "additionalProperties": .bool(false)])
                var definition = J.object(["operations": .array([.object([
                    "id": .string(operation), "resources": .array([.string("apple")]), "input": schema, "output": schema,
                    "execution": .object(["adapter": .string("host"), "capability": .string("apple"),
                        "profile": .object(["id": .string(profile)]), "action": .string(read ? "read" : "create"),
                        "version": .number(1)]), "availability": .array([.string("view")]),
                    "effects": .array(read ? [.string("read")] : [.string("create"), .string("outbound")])])])])
                if !read {
                    create = .object(["id": .string("create"), "operation": .string("create"),
                        "input": .object(["title": .string("$state.new-title")])])
                }
                if let root = ProcessInfo.processInfo.environment["AIDES_CALENDAR_HANDOFF_ROOT"] {
                    func load(_ path: String) throws -> J {
                        let url = URL(fileURLWithPath: root).appending(path: "comp-" + name + "/component/" + path + ".json")
                        return try JSONDecoder().decode(J.self, from: Data(contentsOf: url))
                    }
                    let folder = URL(filePath: root).appending(path: "comp-" + name + "/component")
                    let unpacked = try UnpackedComponentFixture(at: folder)
                    manifest = unpacked.manifest
                    definition = try unpacked.connector(connector)
                    let page = try load("views/" + entry)
                    if read {
                        let get = try #require(page.items("actions").first { $0.fieldID == "details" })
                        #expect(get["operation"] == .string("get"))
                        #expect(get["input"] == .object(["id": .string("$row.id"), "start": .string("$row.start")]))
                    } else { create = try #require(page.items("actions").first { $0.fieldID == "create" }) }
                }
                packages.append(.object(["id": package, "generation": .string(UUID().uuidString), "manifest": manifest,
                    "connectors": .object([connector: definition]), "memberAreas": .array([area]),
                    "presentations": .object(["view." + entry: .number(4)]), "hostRequirements": .object(["apple": .number(1)])]))
                bindings.append(.object(["id": link, "kind": .string("connector"), "enabled": .bool(true),
                    "installation": package, "area": area, "entry": .string(connector), "version": .number(1),
                    "operations": actions, "selectionRestricted": .bool(false), "resources": .array([.string("apple")]),
                    "apple": .object(["profile": .string(profile), "revision": .number(1), "actions": actions,
                        "device": .string(device.uuidString), "label": .string("Shared")])]))
                let view = J.object(["id": .string(UUID().uuidString), "kind": .string("view"), "entry": .string(entry),
                    "installation": package, "area": area, "enabled": .bool(true), "connector": link,
                    "version": .number(1), "connectorVersion": .number(1)])
                bindings.append(view)
                if read { source = view }
            }
            catalog = .object(["workspaceID": .string(calendar.fixture.workspace.uuidString), "memberships": .bool(true),
                "revision": .number(1), "selectionHandoffs": .bool(true), "areaEnabled": .bool(true),
                "bindings": .array(bindings), "installations": .array(packages), "hostCapabilities": HostCapability.advertisement])
            let engine = CalendarOperations(provider: calendar)
            var input = calendar.fixture.create
            input["alarmMinutes"] = .number(15)
            input["frequency"] = .string("weekly")
            input["count"] = .number(4)
            input["notes"] = .string("Do not copy")
            _ = try await engine.execute(calendar.request("create", input))
            let row = try calendar.preview()
            detail = try await engine.execute(calendar.request("get", ["id": row["id"]!, "start": row["currentStart"]!]))
            client = ComponentClient(area: calendar.fixture.area) { [unowned self] fields in
                let request = J.object(fields)
                requests.append(request)
                switch request.text("action") {
                case "catalog": return catalog
                case "page": return .object(["page": .object(["actions": .array([create])])])
                case "invoke":
                    invocations.append(request)
                    if request.text("operation") == "get" {
                        let read = try await engine.execute(calendar.request("get", try #require(request["input"]?.objectValue)))
                        return .object(["status": .string("ok"), "data": read])
                    }
                    return .object(["status": .string("waiting"), "summary": .string("Review"),
                        "review": .object(["operation": .string("create")]), "approval": request["requestID"]!,
                        "pickup": .bool(true), "executionDevice": .string(target.uuidString)])
                case "approve":
                    if request["allow"] == .bool(false) { return .object(["status": .string("denied")]) }
                    let input = try #require(invocations.last?["input"]?.objectValue)
                    let call = reminder.call("create", input, resource: reminder.cloud.resource(reminder.call("selectSource")))
                    let change = try SystemReminderChange(input: SystemReminderInput(call), before: nil)
                    var item = try #require(change.after)
                    item.nativeID = UUID().uuidString
                    written.append(item.values)
                    if corruptReadBack { item.values.minutesBefore = 15 }
                    return .object(["status": .string("ok"), "data": .object([
                        "source": .string("apple.reminders"), "notificationOwner": .string("system"),
                        "items": .array([try item.projection(call, in: reminder.cloud)])])])
                default: throw AppleFailure.invalid
                }
            }
            await client.refresh(force: true)
        }

        func delivery() throws -> CalendarReminderDelivery {
            let selection = try #require(CalendarReminderSelection(detail: detail, row: detail))
            let target = try #require(client.calendarReminderTargets(from: source).first)
            return CalendarReminderDelivery(target, selection: selection, client: client, online: { [unowned self] in online })
        }
    }

    @Test func onlyCalendarKeepsAnAlert() async throws {
        for remote in [false, true] {
            let f = Fixture()
            try await f.setup()
            let delivery = try f.delivery()
            #expect(f.invocations.isEmpty)
            await delivery.review()
            await delivery.review()
            let pending = try #require(delivery.waiting)
            #expect(f.written.isEmpty)
            #expect(f.invocations.map { $0.text("operation") } == ["get", "create"])
            let copy = try #require(f.invocations.last)
            #expect(copy["selectionSource"]?["page"] == f.source["id"])
            #expect(copy["input"] == .object(["title": .string("Meeting")]))
            #expect(!copy.prettyJSON.contains("Do not copy"))
            if remote { await delivery.pickup(pending, interval: .milliseconds(1)) }
            else { await delivery.decide(pending, allow: true) }
            await delivery.decide(pending, allow: true)
            await delivery.review()
            #expect(delivery.saved)
            #expect(f.written == [SystemReminderValues(title: "Meeting")])
            #expect(f.calendar.state.withLock { $0.commits == [false] && $0.rows.first?.alarms == [15] })
            #expect(f.requests.filter { $0.text("action") == "approve" }.count == 1)
        }
    }

    @Test func noCopyAfterChangeOrRevocation() async throws {
        for index in 0..<7 {
            let f = Fixture()
            try await f.setup()
            let delivery = try f.delivery()
            switch index {
            case 0: f.calendar.state.withLock { $0.rows[0].metadata = "changed" }
            case 1: f.calendar.state.withLock { $0.access = .denied }
            case 2: f.online = false
            case 3: f.catalog = f.catalog.updating("areaEnabled", .bool(false))
            case 4: f.catalog = f.catalog.updating("selectionHandoffs", .bool(false))
            case 5: f.create = .null
            default:
                let bindings = f.catalog.items("bindings").map {
                    $0 == delivery.target.page ? $0.updating("area", .string(UUID().uuidString)) : $0
                }
                f.catalog = f.catalog.updating("bindings", .array(bindings))
            }
            await delivery.review()
            #expect(delivery.waiting == nil && !delivery.saved)
            #expect(!f.invocations.contains { $0.text("operation") == "create" })
        }
    }

    @Test func failedAndUnknownCannotReplay() async throws {
        for index in 0..<4 {
            let f = Fixture()
            try await f.setup()
            let delivery = try f.delivery()
            if index == 0 { f.target = UUID() }
            if index == 1 { f.corruptReadBack = true }
            await delivery.review()
            if index == 0 { #expect(delivery.waiting == nil) }
            else {
                let pending = try #require(delivery.waiting)
                if index == 2 { delivery.close() }
                await delivery.decide(pending, allow: index != 3)
            }
            await delivery.review()
            #expect(!delivery.saved)
            #expect(f.written.count == (index == 1 ? 1 : 0))
            #expect(f.invocations.count == 2)
        }
    }
}
