import AidesCore
import Foundation
import Testing

struct EcoELinkTests {
    typealias Value = ComponentJSON

    private func operation(_ profile: String, id: String = "open", connection: String? = nil,
                           caller: String = "view") -> Value {
        .object(["id": .string(id), "connection": .string(connection ?? profile),
                 "availability": .array([.string(caller)]), "resources": .array([.string("selection")]),
                 "execution": .object(["adapter": .string("host"), "version": .number(1),
                    "capability": .string("service"), "action": .string("read"),
                    "profile": .object(["id": .string(profile)])])])
    }

    private func result(_ id: String, _ link: String) -> Value {
        .object(["id": .string(id), "link": .string(link)])
    }

    @Test func onlyReadHandoffsKeepTheCurrentList() {
        let read = ServiceLinks(operation: operation("toggl"),
            result: result("42-0", "https://track.toggl.com/timer"), resources: ["42-0"])
        let write: Value = .object(["id":.string("copy"), "execution":.object([
            "adapter":.string("host"), "capability":.string("service"), "version":.number(1),
            "action":.string("create"), "profile":.object(["id":.string("canva")])])])
        let copy = ServiceLinks(operation: write, result: result("DEXAMPLE123", "https://www.canva.com/d/abc"))
        #expect(read?.readOnly == true)
        #expect(copy?.readOnly == false)
    }

    @Test func googleBindsBothTheCalendarAndEventWithoutAliasesOrExtras() {
        let op = operation("googlecalendar")
        let calendar = "Team+Home@group.calendar.google.com"
        let encoded = "ZXZlbnQxMjMgVGVhbStIb21lQGdyb3VwLmNhbGVuZGFyLmdvb2dsZS5jb20"
        let path = "/calendar/event?eid=" + encoded
        func links(_ url: String, _ event: String = "event123", _ calendars: [String]? = nil) -> ServiceLinks? {
            ServiceLinks(operation: op, result: result(event, url), resources: calendars ?? [calendar])
        }
        #expect(ServiceLinks.privateOutput(op))
        #expect(!ServiceLinks.privateOutput(operation("googlecalendar", id:"events")))
        for host in ["www.google.com", "calendar.google.com"] {
            let url = "https://" + host + path
            let approved = links(url)
            #expect(approved?.destinations.first?.url.absoluteString == url)
            #expect(approved?.matches(resource:calendar) == true)
            #expect(approved?.matches(resource:calendar.lowercased()) == false)
            #expect(links(url, "event124") == nil)
            #expect(links(url, "event123", [calendar.lowercased()]) == nil)
            #expect(links(url, "event123", [calendar, "user@invalid.test"]) == nil)
            #expect(links(url, "event123", []) == nil)
            for extra in ["=", "&authuser=0", "#item", "&eid=" + encoded, "%3D", "/"] {
                #expect(links(url + extra) == nil)
            }
        }
        for wrong in ["http://www.google.com", "https://google.com", "https://www.google.com.evil.test",
                      "https://www.google.com@bad.test", "https://calendar.google.com:443"] {
            #expect(links(wrong + path) == nil)
        }
        let reply = result("event123", "https://www.google.com" + path)
        for bad in [operation("googlecalendaragent"), operation("googlecalendar", id:"detail"),
                    operation("googlecalendar", caller:"agent"), operation("googlecalendar", connection:"gmail")] {
            #expect(ServiceLinks(operation: bad, result: reply, resources: [calendar]) == nil)
        }
    }

    @Test func outlookUsesOnlyTheVerifiedTenantAndExactlyEncodedEvent() {
        let op = operation("outlookcalendar")
        let owner = "9188040d-6c67-4c5b-b112-36a304b66dad:user"
        let staff = "11111111-2222-3333-4444-555555555555:user"
        let event = "AAM-123_==", calendar = "AAM-cal-9=="
        func links(_ link: String) -> ServiceLinks? {
            ServiceLinks(operation: op, result: result(event, link), resources: [calendar])
        }
        #expect(ServiceLinks.privateOutput(op))
        for (root, expected, other) in [("https://outlook.live.com", owner, staff),
                                         ("https://outlook.office365.com", staff, owner)] {
            let link = root + "/calendar/item/AAM-123_%3D%3D"
            let accepted = links(link)
            #expect(accepted?.matches(resource:calendar) == true)
            #expect(accepted?.matches(resource:"AAM-cal-8==") == false)
            #expect(accepted?.matchesOutlook(subject:expected) == true)
            #expect(accepted?.matchesOutlook(subject:other) == false)
            #expect(accepted?.matchesOutlook(subject:"oauth") == false)
            #expect(accepted?.matchesOutlook(subject:nil) == false)
            #expect(accepted?.matchesOutlook(subject:expected + ":extra") == false)
            for invalid in [link + "?auth=0", link + "#detail", link + "/", link.lowercased(),
                            root + "/calendar/item/AAM-124_%3D%3D", root + "/calendar/item/" + event,
                            root + "/owa/?itemid=AAM-123_%3D%3D&exvsurl=1&path=/calendar/item",
                            root + ".invalid/calendar/item/AAM-123_%3D%3D"] {
                #expect(links(invalid) == nil)
            }
        }
    }

    @Test func timerRequiresCanonicalSelectedWorkspaceAndProjectAndNeverPassesThemToTheSite() {
        let op = operation("toggl"), url = "https://track.toggl.com/timer"
        #expect(ServiceLinks.privateOutput(op))
        #expect(!ServiceLinks.privateOutput(operation("toggl", id:"summary")))
        for item in ["919-10", "919-0"] {
            let reply = result(item, url)
            let approved = ServiceLinks(operation: op, result: reply, resources: [item])
            #expect(approved?.destinations.first?.url.absoluteString == url)
            #expect(approved?.matches(resource:nil) == true)
            #expect(approved?.matches(resource:"922-0") == false)
            #expect(ServiceLinks(operation: op, result: reply, resources: ["1-0"]) == nil)
            #expect(ServiceLinks(operation: op, result: reply, resources: [item, "1-0"]) == nil)
            for extra in ["/", "?workspace=919", "#timer", "/start", "?user=1"] {
                #expect(ServiceLinks(operation: op, result: result(item, url + extra), resources: [item]) == nil)
            }
        }
        for item in ["0-0", "01-1", "1-01", "1-00", "1--1", "9007199254740992-0", "1-2\n", "1", "1-a"] {
            #expect(ServiceLinks(operation: op, result: result(item, url), resources: [item]) == nil)
        }
        let reply = Value.object(["id":.string("1-0"), "link":.string(url), "token":.string("fixture")])
        #expect(ServiceLinks(operation: op, result: reply, resources: ["1-0"]) == nil)
    }
}
