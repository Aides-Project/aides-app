import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX03aFilesTests {
    private let path = ["remote.php", "dav", "files", "user", "Work Space", "notes.txt"]
    private let history = ["remote.php", "dav", "versions", "user", "versions", "143"]

    private func rows(_ path: [String], _ entries: [(String,String)]) throws -> [DAVRow] {
        let endpoint = try ServiceEndpoint(bound: "https://origin.test:8443/office", privateNetwork: false)
        let base = try endpoint.url(segments: path).path(percentEncoded: true)
        let items = entries.map { key, props in
            """
            <d:response><d:href>\(base)\(key)</d:href><d:propstat><d:prop>\(props)</d:prop>
            <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
            """
        }.joined()
        let body = "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">\(items)</d:multistatus>"
        let response = ServiceResponse(status: 207, headers: [:], body: Data(body.utf8))
        return try DAVPage.parse(response: response, endpoint: endpoint, path: path, depth: 1).rows
    }

    @Test func scopesAndCallers() throws {
        let routes = GroupX03a.routes
        #expect(routes.count == WebDAVService.routes.count + 1)
        #expect(routes.allSatisfy { $0.profile == "nextcloud" && $0.scopes.contains("dav.list") })
        #expect(routes.filter { $0.callers.contains("agent") }.map(\.operation).sorted() == ["browse", "inspect"])
        #expect(routes.filter { $0.callers.contains("widget") }.map(\.operation) == ["snapshot"])
        #expect(!routes.contains { $0.uses.contains(.cloudModel) || $0.action == "delete" })
        let versions = try #require(routes.first { $0.operation == "versions" })
        #expect(versions.scopes == ["dav.list", "dav.versions"])
        #expect(versions.callers == ["view"])
        #expect(versions.inputs == ["path", "etag"])
        #expect(!WebDAVService.routes.contains { $0.operation == "versions" })
    }

    @Test func identityRequiresFreshStrongTagAndDecimalFileID() throws {
        let record = "<d:resourcetype/><d:getetag>\"v2\"</d:getetag><oc:fileid>143</oc:fileid>"
        let valid = try #require(rows(path, [("", record)]).first)
        #expect(try NextcloudFiles.selection(valid, etag: "\"v2\"", draft: .object([:])) == "143")
        for invalid in ["\"v1\"", "W/\"v2\"", "", "*", "\"v2\",\"v1\""] {
            #expect(throws: (any Error).self) {
                try NextcloudFiles.selection(valid, etag: invalid, draft: .object([:]))
            }
        }
        for bad in ["", "0", "../22", "abc", "42/restore", "42%2F", "1?query"] {
            let row = try #require(rows(path, [("", record.replacingOccurrences(of: "143", with: bad))]).first)
            #expect(throws: (any Error).self) {
                try NextcloudFiles.selection(row, etag: "\"v2\"", draft: .object([:]))
            }
        }
    }

    @Test func historyCannotBeUsedAsAFileReference() throws {
        let own = "<d:resourcetype><d:collection/></d:resourcetype>"
        let file = "<d:resourcetype/><d:getcontentlength>23</d:getcontentlength><d:getetag>\"secret\"</d:getetag>"
        let valid = try rows(history, [("/", own), ("/1640000000", file), ("/1740000000", file)])
        let result = try NextcloudFiles.history(valid, folder: history)
        #expect(result.map { $0["name"] } == [.string("1740000000"), .string("1640000000")])
        #expect(result.allSatisfy { $0["path"] == .string("") && $0["etag"] == .string("") })
        #expect(throws: (any Error).self) { try NextcloudFiles.history(valid, folder: path) }
        for key in ["/restore", "/%2F", "/%2e%2e", "/1/restore", "/999999999999999999999"] {
            #expect(throws: (any Error).self) {
                try NextcloudFiles.history(rows(history, [("/", own), (key, file)]), folder: history)
            }
        }
    }

    @Test func fileFlagsCannotBroadenAnACL() throws {
        let read = "<d:current-user-privilege-set><d:privilege><d:read/></d:privilege></d:current-user-privilege-set>"
        let view = try #require(rows(path, [("", read + "<oc:permissions>GW</oc:permissions>")]).first)
        #expect(!NextcloudFiles.allows(view, acl: view.canUpdate, flag: "W"))
        let restricted = try #require(rows(path, [("", read + "<oc:permissions>G</oc:permissions>")]).first)
        #expect(!NextcloudFiles.allows(restricted, acl: true, flag: "W"))
        #expect(NextcloudFiles.allows(view, acl: true, flag: "W"))
    }

    @Test func recentFilesAreStableAndBounded() {
        let rows = Dictionary(uniqueKeysWithValues: (0..<10).map {
            (String($0), CJ.object(["modified": .string("2026-12-24T12:00:00Z"), "name": .string(String($0))]))
        })
        let result = NextcloudFiles.recent(rows)
        #expect(result.compactMap { $0["name"]?.stringValue } == (0..<8).map(String.init))
        #expect(NextcloudFiles.recent([:]).isEmpty)
    }
}
