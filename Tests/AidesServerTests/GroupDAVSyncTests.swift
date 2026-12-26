import Foundation
import Testing
@testable import AidesServer

struct GroupDAVSyncTests {
    private let endpoint = "https://origin.test/cloud"
    private let path = ["remote.php","dav","calendars","me","work"]
    private let base = "/cloud/remote.php/dav/calendars/me/work/"
    private let token = "http://sabre.io/ns/sync/"

    private func entry(_ name: String, _ status: Int? = nil) -> String {
        let statusLine = "<status>HTTP/1.1 \(status ?? 200) Result</status>"
        let props = "<propstat><prop><getetag>\"v1\"</getetag></prop>\(statusLine)</propstat>"
        return "<response><href>\(base)\(name)</href>\(status == nil ? props : statusLine)</response>"
    }

    private func delta(_ rows: String, end: String, prior: String? = nil) async throws -> ServiceSyncPage {
        let xml = "<multistatus xmlns=\"DAV:\">\(rows)<sync-token>\(end)</sync-token></multistatus>"
        return try await DAVClient.delta(.init(status:207,headers:[:],body:Data(xml.utf8)),
                                         endpoint:ServiceEndpoint(official:endpoint),path:path,prior:prior) {
            .string($0.name)
        }
    }

    @Test func interruptedRoundAndExplicitDeletion() async throws {
        var work = SyncCheckpoint(lock:"epoch",queryVersion:"dav-v1",mode:.delta,selector:"work")
        let one = token + "1", two = token + "2", three = token + "3"
        try work.accept(await delta(entry("old.ics"),end:one),profile:"caldav")
        try work.publish()
        let first = try await delta(entry("old.ics",404) + entry("new.ics") + entry("",507),end:two,prior:one)
        try work.accept(first,profile:"caldav")
        work = try JSONDecoder().decode(SyncCheckpoint.self,from:JSONEncoder().encode(work))
        #expect(work.committed?.token == one)
        #expect(work.committed?.rows == ["old.ics":.string("old.ics")])
        #expect(work.cursor.next == two)
        let second = try await delta(entry("also.ics"),end:three,prior:two)
        try work.accept(second,profile:"caldav")
        try work.publish()
        #expect(work.committed?.token == three)
        #expect(work.committed?.rows == ["new.ics":.string("new.ics"),"also.ics":.string("also.ics")])
    }

    @Test func expiryIsDistinctFromRevocation() async throws {
        let prior = token + "1"
        let host = try ServiceEndpoint(official:endpoint)
        func denied(_ reason: String) async throws -> ServiceSyncPage {
            let body = Data("<error xmlns=\"DAV:\"><\(reason)/></error>".utf8)
            return try await DAVClient.delta(.init(status:403,headers:[:],body:body),endpoint:host,path:path,prior:prior) { _ in .null }
        }
        guard case .expired = try await denied("valid-sync-token") else { Issue.record("Expected expiry"); return }
        await #expect(throws: ComponentAdapterError.denied) { try await denied("need-privileges") }
        await #expect(throws: ComponentAdapterError.denied) { try await delta(entry("x",403),end:token + "2",prior:prior) }
        await #expect(throws: ComponentAdapterError.invalid) { try await delta(entry("x",404),end:prior) }
        await #expect(throws: ComponentAdapterError.conflict) { try await delta(entry("",507),end:prior,prior:prior) }
    }

    @Test func activeTokenOnlyEntersXML() throws {
        let host = try ServiceEndpoint(official:endpoint)
        let request = DAVRead.sync(token:token + "1?a=b&c=d")
        let plan = try request.plan(on:host,path:path,action:"refresh",headers:[:],profile:"caldav")
        #expect(plan.method == "REPORT" && plan.headers["depth"] == "0" && !plan.mutating)
        #expect(String(decoding:plan.body!,as:UTF8.self).contains("?a=b&amp;c=d</d:sync-token>"))
        #expect(throws: ComponentAdapterError.denied) {
            try request.plan(on:host,path:path,action:"read",headers:[:],profile:"caldav")
        }
        for bad in ["relative/path", "urn:sync:\n42", "https://origin.test/>", "https://secret@origin.test/1", "urn:x#part", ""] {
            #expect(throws: ComponentAdapterError.invalid) { try DAVRead.checkToken(bad) }
        }
    }

    @Test func etagSnapshotRejectsPartialResults() async throws {
        let host = try ServiceEndpoint(official:endpoint)
        let own = """
        <response><href>\(base)</href><propstat><prop>
        <resourcetype><collection/><c:calendar xmlns:c="urn:ietf:params:xml:ns:caldav"/></resourcetype>
        <current-user-privilege-set><privilege><read/></privilege></current-user-privilege-set>
        </prop><status>HTTP/1.1 200</status></propstat></response>
        """
        func snapshot(_ tail: String) async throws -> ServiceSyncPage {
            let xml = "<multistatus xmlns=\"DAV:\">\(own)\(tail)</multistatus>"
            let rows = try DAVPage.parse(response:.init(status:207,headers:[:],body:Data(xml.utf8)),
                                         endpoint:host,path:path,depth:1).rows
            return try await DAVClient.snapshot(rows,collection:rows[0],kind:"calendar",
                                                previous:["x":.object(["etag":.string("\"v1\"")])]) { _ in
                throw ComponentAdapterError.failed
            }
        }
        _ = try await snapshot(entry("x"))
        await #expect(throws: ComponentAdapterError.invalid) { try await snapshot(entry("x",404)) }
        await #expect(throws: ComponentAdapterError.denied) { try await snapshot(entry("x",403)) }
    }
}
