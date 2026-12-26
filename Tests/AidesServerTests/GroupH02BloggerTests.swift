import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH02BloggerTests {
    private let path = ["blogger", "v3", "blogs", "123", "posts", "456", "publish"]

    @Test func emptyRPCIsOnlyAnApprovedUpdate() throws {
        let google = try ServiceEndpoint(official: "https://www.googleapis.com")
        let tag = ["If-Match": "\"version\""]
        let op = ServiceCommand.bloggerPublish
        let plan = try op.prepare(on: google, path: path, action: "update", headers: tag, profile: "blogger")
        #expect(plan.mutating && plan.method == "POST")
        #expect(plan.body == Data())
        #expect(plan.headers == ["if-match": "\"version\""])
        for action in ["read", "refresh", "create", "send", "delete"] {
            #expect(throws: ComponentAdapterError.denied) {
                try op.prepare(on: google, path: path, action: action, headers: [:], profile: "blogger")
            }
        }
        for profile in ["gmail", "googlecalendar", "bloggeragent"] {
            #expect(throws: ComponentAdapterError.denied) {
                try op.prepare(on: google, path: path, action: "update", headers: [:], profile: profile)
            }
        }
        for invalid in [Array(path.dropLast()), path + ["other"], ["blogger","v3","blogs","0","posts","456","publish"]] {
            #expect(throws: ComponentAdapterError.denied) {
                try op.prepare(on: google, path: invalid, action: "update", headers: [:], profile: "blogger")
            }
        }
        for headers in [["If-Match": "*"], ["If-Match": "W/\"weak\""], ["Authorization": "fixture"], ["Prefer": "draft"]] {
            #expect(throws: ComponentAdapterError.denied) {
                try op.prepare(on: google, path: path, action: "update", headers: headers, profile: "blogger")
            }
        }
        for generic in [ServiceCommand.post(.object([:])), .patch(.object([:])), .replace(.object([:]))] {
            #expect(throws: ComponentAdapterError.denied) {
                try generic.prepare(on: google, path: path, action: "update", headers: [:], profile: "blogger")
            }
        }
    }

    @Test func scheduleIsBoundToOnePostAndOneInstant() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let base: [String: CJ] = ["resource": .string("123"), "id": .string("456"), "audience": .string("public")]
        let scheduled = CJ.object(base.merging(["when": .string("2030-10-27T10:00:00-04:00")]) { _, new in new })
        let date = URLQueryItem(name: "publishDate", value: "2030-10-27T14:00:00Z")
        try GroupHTTP.bloggerPublish(operation: "publish", input: .object(base), selector: "123", path: path, query: [])
        try GroupHTTP.bloggerPublish(operation: "schedule", input: scheduled, selector: "123", path: path, query: [date], now: now)
        for query in [[], [date, date], [.init(name: "publishDate", value: "2030-10-27T14:01:00Z")],
                      [date, .init(name: "_method", value: "delete")]] {
            #expect(throws: ComponentAdapterError.denied) {
                try GroupHTTP.bloggerPublish(operation: "schedule", input: scheduled, selector: "123", path: path,
                                             query: query, now: now)
            }
        }
        for (operation, selector) in [("publish", "123"), ("schedule", "777"), ("edit", "123")] {
            #expect(throws: ComponentAdapterError.denied) {
                try GroupHTTP.bloggerPublish(operation: operation, input: scheduled, selector: selector, path: path,
                                             query: [date], now: now)
            }
        }
        #expect(throws: ComponentAdapterError.denied) {
            try GroupHTTP.bloggerPublish(operation: "schedule", input: scheduled, selector: "123", path: path,
                                         query: [date], now: Date(timeIntervalSince1970: 2_000_000_000))
        }
    }
}
