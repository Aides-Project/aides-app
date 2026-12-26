import Foundation
import Testing
@testable import AidesServer

struct EcoN17ArchiveTests {
    @Test func strictPublicHistorySegment() throws {
        let endpoint = try ServiceEndpoint(official: "https://data.sec.gov")
        let request = try ServiceCommand.get.prepare(on: endpoint, path: [], action: "read",
            headers: ["User-Agent": "Aides/fixture operator@example.invalid"])
        func check(_ name: String) throws {
            let url = try endpoint.url(segments:["submissions", name])
            try PublicServiceAPI.check(request, endpoint:endpoint, url:url, limit:2 << 20)
        }
        try check("CIK0000320193-submissions-001.json")
        try check("CIK0000320193.json")
        for segment in ["CIK0000320193-submissions-01.json","CIK0000320193-submissions-0001.json",
                        "CIK0000320193-submission-001.json","CIK000320193-submissions-001.json",
                        "CIK0000320193-submissions-001.xml","CIK0000320193-submissions-001.json.html"] {
            #expect(throws: ComponentAdapterError.denied) { try check(segment) }
        }
    }
}
