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

extension GroupDAVScheduleTests {
    private var principal: [String] { DAVRead.root + ["principals", "users", "me"] }

    private var collection: String {
        """
        <owner><href>\(root)principals/users/me/</href></owner>
        <current-user-principal><href>https://origin.test:8443\(root)principals/users/me</href></current-user-principal>
        <resourcetype><collection/><c:calendar/></resourcetype>
        <current-user-privilege-set><privilege><read/></privilege></current-user-privilege-set>
        """
    }

    private var account: String {
        """
        <c:calendar-home-set><href>\(root)calendars/me/</href></c:calendar-home-set>
        <c:calendar-user-address-set>
          <href>mailto:Me@Example.ORG</href><href>MAILTO:ME+work@Example.org</href>
          <href>mailto:me@example.org</href><href>\(root)principals/users/me/</href>
          <href>urn:uuid:7385ee31-4a42-4f4b-be7e-9ed39c249f38</href>
        </c:calendar-user-address-set>
        """
    }

    private func replay(_ collection: String, _ account: String?, extra: String = "") async throws -> Set<String> {
        let scope = try DAVScope(profile: "caldav", uid: "me")
        return try await DAVSchedule.addresses(in: site(), scope: scope, path: path, selector: "work", options: {
            .init(status: 204, headers: ["dav": "1, calendar-access,\tcalendar-auto-schedule, <https://example.org/ext>"], body: Data())
        }, fetch: { target in
            if target == path {
                return response(root + "calendars/me/work/", collection)
            }
            #expect(target == principal)
            let account = try #require(account, "The principal must not be contacted after a failed ownership check")
            return response(root + "principals/users/me/", account, extra: extra)
        })
    }

    @Test func requestsOnlyScopedDepthZeroIdentityProperties() throws {
        let endpoint = try site().endpoint
        func query(_ target: [String], profile: String = "caldav") throws -> String {
            let plan = try DAVRead.scheduling.plan(on: endpoint, path: target, action: "update", headers: [:], profile: profile)
            #expect(plan.method == "PROPFIND" && !plan.mutating && plan.headers["depth"] == "0")
            return String(decoding: try #require(plan.body), as: UTF8.self)
        }
        let identity = try query(principal)
        #expect(identity.contains("<c:calendar-user-address-set/>") && identity.contains("<c:calendar-home-set/>"))
        let access = try query(path)
        #expect(access.contains("<d:current-user-principal/>") && access.contains("<d:owner/>"))
        #expect(!access.contains("calendar-user-address-set"))
        #expect(throws: ComponentAdapterError.denied) { try query(path, profile: "carddav") }
        #expect(throws: ComponentAdapterError.denied) { try query(path + ["a.ics"]) }
        #expect(throws: ComponentAdapterError.denied) { try query(DAVRead.root + ["files", "me", "work"]) }
    }

    @Test func aliasesOnlyAfterCheckingBothIdentities() async throws {
        let aliases = try await replay(collection, account)
        #expect(aliases == ["me@example.org", "me+work@example.org"])
        let uid = "principals/users/me"
        for bad in [
            collection.replacingOccurrences(of: uid + "/", with: "principals/users/owner/"),
            collection.replacingOccurrences(of: uid + "</href>", with: "principals/users/other</href>"),
            collection.replacingOccurrences(of: "origin.test", with: "wrong.test"),
            collection.replacingOccurrences(of: "/cloud/", with: "/other/"),
            collection.replacingOccurrences(of: "<owner>", with: "<owner><href>/extra</href>"),
            collection.replacingOccurrences(of: "<read/>", with: "<write/>"),
            collection.replacingOccurrences(of: "owner", with: "unsupported"),
            collection.replacingOccurrences(of: "<c:calendar/>", with: "")
        ] {
            let result = try await replay(bad, nil)
            #expect(result.isEmpty)
        }
    }

    @Test func addressSetsRejectAmbiguityAndFailedProperties() async throws {
        for invalid in ["mailto:x@y.test?cc=b@a.test", "mailto:x%0d%0a@y.test", "mailto:a@b.test,b@b.test",
                        "mailto:a..b@c.test", "mailto:x@-evil.test", "mailto:x@a.test\n", "https://other.test/me",
                        "mailto:x@a.test</href><href><bad/>", "mailto:x@a.test</href><c:href/> <href>mailto:x@a.test"] {
            let result = try await replay(collection, account.replacingOccurrences(of: "mailto:Me@Example.ORG", with: invalid))
            #expect(result.isEmpty)
        }
        for bad in [account.replacingOccurrences(of: "calendars/me/", with: "calendars/other/"),
                    account.replacingOccurrences(of: "c:calendar-user-address-set", with: "calendar-user-address-set"),
                    account + "<c:calendar-user-address-set/>"] {
            let result = try await replay(collection, bad)
            #expect(result.isEmpty)
        }
        let denied = """
        <propstat><prop><c:calendar-user-address-set/></prop><status>HTTP/1.1 403 Forbidden</status></propstat>
        """
        let result = try await replay(collection, account, extra: denied)
        #expect(result.isEmpty)
    }

    @Test func capabilityIsExactAndRequiredBeforeDiscovery() async throws {
        let scope = try DAVScope(profile: "caldav", uid: "me")
        for header in ["", "calendar-schedule", "calendar-auto-schedule-extra",
                       "<urn:other,calendar-auto-schedule,other>", "1, calendar-access"] {
            let result = try await DAVSchedule.addresses(in: site(), scope: scope, path: path, selector: "work", options: {
                .init(status: 200, headers: ["allow": "calendar-auto-schedule", "dav": header], body: Data())
            }, fetch: { _ in throw ComponentAdapterError.failed })
            #expect(result.isEmpty)
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await DAVSchedule.addresses(in: site(), scope: scope, path: path, selector: "other",
                options: { throw ComponentAdapterError.failed }, fetch: { _ in throw ComponentAdapterError.failed })
        }
        await #expect(throws: CancellationError.self) {
            try await DAVSchedule.addresses(in: site(), scope: scope, path: path, selector: "work", options: {
                .init(status: 200, headers: ["dav": "calendar-auto-schedule"], body: Data())
            }, fetch: { _ in throw CancellationError() })
        }
    }

    @Test func weakOrUnavailableScheduleTagNeverProvidesARevision() throws {
        let endpoint = try site().endpoint
        let missing = "<propstat><prop><c:schedule-tag/></prop><status>HTTP/1.1 404 Not Found</status></propstat>"
        for value in ["W/\"rev\"", "", "*", "rev", "\"a\",\"b\""] {
            let tag = value.isEmpty ? "" : "<c:schedule-tag>\(value)</c:schedule-tag>"
            let data = response(root + "calendars/me/work/item.ics", "<getetag>\"v\"</getetag>" + tag,
                                extra: value.isEmpty ? missing : "")
            let page = try DAVPage.parse(response: data, endpoint: endpoint, path: path, depth: 1)
            let row = try #require(page.rows.first)
            try row.requireReadable()
            #expect(row.properties["schedule-tag"] == nil && row.etag == "\"v\"")
        }
    }
}
