import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX03aMetadataTests {
    private func result(_ status: String) -> CJ {
        let row: [String:CJ] = [
            "name":.string("report.txt"), "kind":.string("file"), "modified":.string("2026-12-24T12:00:00Z"),
            "code":.int(200), "size":.int(14), "path":.string("private-root/report.txt"),
            "etag":.string("\"private-version\""), "detail":.string("private-provider-error"),
            "source":.string("private-name"), "unexpected":.string("private-field")
        ]
        let denied = row.merging(["code":.int(403), "name":.string("private-file")]) { _, new in new }
        return .object(["status":.string(status), "path":.string("private-root"),
                        "items":.array([.object(row), .object(denied)]), "source":.string("private-alias"),
                        "asOf":.string("2026-12-24T12:00:00Z"), "next":.int(2), "retryAfter":.int(5),
                        "summary":.array([.object(row)]), "unexpected":.string("private-field")])
    }

    @Test(arguments: ["ok","partial","empty","offline","restricted","rateLimited","unavailable","unsupported"])
    func allResultsUseTheSameAllowList(status: String) throws {
        let projection = try NextcloudAgentMetadata.project(result(status))
        let serialized = String(decoding: try JSONEncoder().encode(projection), as: UTF8.self)
        #expect(!serialized.contains("private-"))
        #expect(projection["source"] == .string("Nextcloud"))
        #expect(projection["path"] == .string(""))
        #expect(projection["summary"] == nil)
        #expect(projection["retryAfter"] == (status == "rateLimited" ? .int(5) : nil))
        let rows = try #require(projection["items"]?.arrayValue)
        if status == "ok" || status == "partial" {
            #expect(projection["next"] == .int(2))
            #expect(rows.first?["name"] == .string("report.txt"))
            #expect(rows.last?["name"] == .string(""))
            #expect(rows.last?["size"] == .int(-1))
            #expect(rows.last?["modified"] == .string(""))
            #expect(rows.last?["code"] == .int(403))
            for row in rows {
                for key in ["path", "etag", "detail"] { #expect(row[key] == .string("")) }
            }
        } else {
            #expect(projection["next"] == nil)
            #expect(rows.isEmpty)
        }
    }
}
