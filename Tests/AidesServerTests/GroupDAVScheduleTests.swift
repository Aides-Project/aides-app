import Foundation
import Testing
@testable import AidesServer

struct GroupDAVScheduleTests {
    private let path = ["remote.php", "dav", "calendars", "me", "work"]
    private let root = "/cloud/remote.php/dav/"

    private func site() throws -> ServiceInstance {
        try ServiceInstance(endpoint: ServiceEndpoint(official: "https://origin.test:8443/cloud"))
    }

    @Test func optionsOnlyOnBoundCalendarCollection() throws {
        let endpoint = try site().endpoint
        let calendar = try DAVScope(profile: "caldav", uid: "me")
        func options(_ scope: DAVScope, _ path: [String]) throws {
            try ServiceCredentials.checkDAV(scope, endpoint: endpoint,
                target: endpoint.url(segments: path, trailingSlash: true), method: "OPTIONS")
        }
        try options(calendar, path)
        for other in [calendar.home, path + ["event.ics"], DAVRead.root,
                      DAVRead.root + ["calendars", "other", "work"]] {
            #expect(throws: ComponentAdapterError.denied) { try options(calendar, other) }
        }
        let contacts = try DAVScope(profile: "carddav", uid: "me")
        #expect(throws: ComponentAdapterError.denied) { try options(contacts, contacts.home + ["work"]) }
    }

    private func response(_ href: String, _ props: String, extra: String = "") -> ServiceResponse {
        let xml = """
        <multistatus xmlns="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
          <response><href>\(href)</href><propstat><prop>\(props)</prop>
          <status>HTTP/1.1 200 OK</status></propstat>\(extra)</response>
        </multistatus>
        """
        return .init(status: 207, headers: [:], body: Data(xml.utf8))
    }

    @Test func multigetKeepsSchedulingAndObjectVersionsDistinct() throws {
        let endpoint = try site().endpoint
        func request(_ profile: String) throws -> String {
            let target = try DAVScope(profile: profile, uid: "me").home + ["work"]
            let plan = try DAVRead.multiget(names: ["a"]).plan(on: endpoint, path: target,
                action: "read", headers: [:], profile: profile)
            return String(decoding: try #require(plan.body), as: UTF8.self)
        }
        #expect(try request("caldav").contains("<c:schedule-tag/>"))
        #expect(try !request("carddav").contains("schedule-tag"))
        let scope = try DAVScope(profile: "caldav", uid: "me")
        let result = response(root + "calendars/me/work/a", """
        <c:calendar-data>fixture</c:calendar-data><getetag>"rev2"</getetag>
        <schedule-tag>"wrong-namespace"</schedule-tag><c:schedule-tag>"sched1"</c:schedule-tag>
        """)
        let page = try DAVPage.parse(response: result, endpoint: endpoint, path: path, depth: 1)
        let row = try #require(page.rows.first)
        #expect(row.properties["schedule-tag"] == "\"sched1\"")
        #expect(row.properties["calendar-data"] == "fixture")
        let headers = try scope.conditions(row.path, action: "update", etag: row.etag)
        #expect(headers == ["if-match": "\"rev2\""])
    }
}
