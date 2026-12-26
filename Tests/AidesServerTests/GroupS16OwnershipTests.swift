import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS16OwnershipTests {
    typealias F = SentrySample

    private func adding(_ fields: String, to body: String) -> String {
        String(body.dropLast()) + "," + fields + "}"
    }

    @Test func eventRequiresEveryExplicitOwnerToMatchBeforeLinking() async throws {
        for fields in [
            #""organization":{"id":"99"},"organizationID":"99""#,
            #""organization":{"id":"12"},"organizationID":99"#,
            #""organization":{"id":99},"organizationID":"12""#,
            #""projectID":"34","project":{"id":"35"}"#,
            #""project":{"id":34},"projectID":"35""#,
            #""project":{}"#, #""project":null"#, #""projectID":false"#,
            #""organization":[] "#, #""organizationID":"012""#, #""organization":{"id":null}"#,
            #""release":{"version":"app@\#(F.sha)","organizationID":"99"}"#
        ] {
            let api = try F.detail(event: adding(fields, to: F.event))
            await #expect(throws: ComponentAdapterError.denied) { try await api.detail() }
        }
    }

    @Test func listAndDetailRejectConflictingOrMalformedOwner() async throws {
        let scope = try F.scope()
        for fields in [
            #""organizationID":"99""#, #""organization":{"id":"99"}"#,
            #""organization":{"id":12},"organizationID":"99""#,
            #""organization":{}"#, #""organization":null"#, #""organizationID":null"#,
            #""projectID":"35""#, #""projectID":null"#, #""projectID":{}"#
        ] {
            let row = adding(fields, to: F.row())
            let list = SentryRead(scope: scope, now: F.now) { _,_ in F.response("[" + row + "]") }
            await #expect(throws: ComponentAdapterError.denied) { try await list.list() }
            let detail = try F.detail(record: adding(fields, to: F.record))
            await #expect(throws: ComponentAdapterError.denied) { try await detail.detail() }
        }
        for replacement in [#""projectID":"34""#, #""project":{"id":null}"#, #""project":{}"#] {
            let body = F.record.replacingOccurrences(of: #""project":{"id":"34"}"#, with: replacement)
            let api = try F.detail(record: body)
            await #expect(throws: ComponentAdapterError.denied) { try await api.detail() }
        }
    }

    @Test func consistentOwnersAndOmittedOptionalFieldsRemainValid() async throws {
        let fields = #""organizationID":"12","organization":{"id":12},"projectID":34"#
        let row = adding(fields, to: F.row())
        let list = try SentryRead(scope: F.scope(), now: F.now) { _,_ in F.response("[" + row + "]") }
        #expect(try await list.list()["status"] == .string("ok"))
        let record = adding(fields, to: F.record)
        let event = adding(fields + #","project":{"id":"34"}"#, to: F.event)
        for api in [try F.detail(), try F.detail(record: record, event: event)] {
            let result = try await api.detail()
            #expect(result["items"]?.list.first?["association"] == .string("deployment"))
        }
    }

    @Test func numericIDsCannotRoundIntoScope() async throws {
        for fields in [#""organizationID":12.0000000000000001"#, #""project":{"id":34.0000000000000001}"#] {
            let api = try F.detail(event: adding(fields, to: F.event))
            await #expect(throws: ComponentAdapterError.invalid) { try await api.detail() }
        }
        #expect(!SentryScope.matches(.number(9_007_199_254_740_992), "9007199254740992"))
        #expect(SentryScope.matches(.string("9007199254740992"), "9007199254740992"))
    }
}
