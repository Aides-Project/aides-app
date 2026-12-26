import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH02ReportTests {
    @Test func onlyReadReports() throws {
        let ga = try ServiceEndpoint(official: ReportRead.analytics)
        let path = ["v1beta", "properties", "23:runReport"]
        let report = CJ.object(["metrics": .array([]), "dateRanges": .array([])])
        for profile in ReportRead.gaProfiles {
            let plan = try ServiceCommand.query(report).prepare(on: ga, path: path, action: "read", headers: [:], profile: profile)
            #expect(plan.method == "POST" && !plan.mutating)
            for command in [ServiceCommand.post(report), .patch(report), .delete, .get,
                            .query(.object(["metrics": .array([]), "dateRanges": .array([]), "mutation": .bool(true)]))] {
                #expect(throws: ComponentAdapterError.denied) {
                    try command.prepare(on: ga, path: path, action: "read", headers: [:], profile: profile)
                }
            }
            for other in [["v1beta", "properties", "23:delete"], ["v1beta", "properties", "23:runReport", "extra"]] {
                #expect(throws: ComponentAdapterError.denied) {
                    try ServiceCommand.query(report).prepare(on: ga, path: other, action: "read", headers: [:], profile: profile)
                }
            }
        }
        let admin = try ServiceEndpoint(official: ReportRead.admin)
        let page = try ReportRead.accountURL(admin, property: "23", query: [.init(name: "pageToken", value: "p+/=")])
        #expect(page.absoluteString.contains("dataStreams?pageToken=p%2B"))
        #expect(throws: ComponentAdapterError.denied) {
            try ReportRead.accountURL(admin, property: nil, query: [.init(name: "access_token", value: "hidden")])
        }
    }

    @Test func consoleSiteIsAnIdentifierOnly() throws {
        let google = try ServiceEndpoint(official: ReportRead.console)
        let (pin, request) = try ServiceEndpoint.searchConsole(site: "https://example.org/travel/")
        #expect(request.absoluteString == "https://www.googleapis.com/webmasters/v3/sites/https%3A%2F%2Fexample.org%2Ftravel%2F/searchAnalytics/query")
        #expect(try pin.validate(request.absoluteString) == request)
        #expect(throws: ServiceTransportError.endpoint) { try google.validate(request.absoluteString) }
        #expect(throws: ServiceTransportError.endpoint) { try pin.validate(request.absoluteString + "?_method=DELETE") }
        #expect(try ReportRead.target("sc-domain:example.org").absoluteString.contains("sc-domain%3Aexample.org"))
        for invalid in ["file:///etc/passwd", "https://other@site.example", "https://example.org/a/../b",
                        "https://example.org/?evil", "https://example.org/%252fhidden", "sc-domain:example.org/foo"] {
            #expect(throws: (any Error).self) { try ReportRead.target(invalid) }
        }
        let read = try ReportRead.post(.object(["startDate": .string("2026-06-01"), "endDate": .string("2026-06-30")]),
                                       analytics: false)
        #expect(!read.mutating && read.method == "POST")
    }
}
