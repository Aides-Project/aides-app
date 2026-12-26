import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum GA4Sample {
    static let account = #"{"accountSummaries":[{"account":"accounts/1","displayName":"Demo","propertySummaries":[{"property":"properties/2","parent":"accounts/1","displayName":"Web"}]}]}"#
    static let web = #"{"dataStreams":[{"name":"properties/2/dataStreams/3","type":"WEB_DATA_STREAM","webStreamData":{"defaultUri":"https://www.example.org/"}}]}"#

    static func response(_ body: String, status: Int = 200) -> ServiceResponse {
        ServiceResponse(status: status, headers: ["content-type": "application/json; charset=UTF-8",
                                                 "retry-after": "45"], body: Data(body.utf8))
    }

    static func api(_ operation: String = "properties", extra: [String:CJ] = [:], widget: Bool = false,
                    send: @escaping @Sendable (GA4API.Read) async throws -> ServiceResponse) throws -> GA4API {
        let resource = operation == "properties" ? nil : "1/2"
        var fields = extra
        if let resource { fields["resource"] = .string(resource) }
        let agent = operation == "compare"
        let scope = try GA4Scope(operation: operation, profile: agent ? "ga4agent" : "ga4",
            caller: agent ? "agent" : (widget ? "widget" : "view"), local: agent, input: .object(fields),
            selector: resource, settings: .object(["resources": .array([.string("1/2")])]),
            subject: "demo", scopes: ["read"])
        return GA4API(scope: scope, now: try GA4Days.parse("2026-03-13"), send: send)
    }
}

struct GroupS15aDirectoryTests {
    @Test func accountPagesAndProjection() async throws {
        let api = try GA4Sample.api { read in
            guard case .accounts(let query) = read, query.first?.value == "100" else { throw ComponentAdapterError.invalid }
            if query.count == 1 { return GA4Sample.response(#"{"nextPageToken":"token"}"#) }
            #expect(query.last == URLQueryItem(name: "pageToken", value: "token"))
            return GA4Sample.response(GA4Sample.account)
        }
        let result = try await api.execute()
        #expect(result["status"] == .string("ok"))
        #expect(result["items"]?.list.first?["resource"] == .string("1/2"))
        let empty = try await GA4Sample.api { _ in GA4Sample.response("{}") }.execute()
        #expect(empty["status"] == .string("empty"))
    }

    @Test func rejectTenantMoveAndInvalidMembership() async throws {
        for body in ["{}", GA4Sample.account.replacingOccurrences(of: "accounts/1", with: "accounts/9"),
                     GA4Sample.account.replacingOccurrences(of: #""parent":"accounts/1""#, with: #""parent":"accounts/9""#)] {
            let api = try GA4Sample.api("report") { request in
                guard case .accounts = request else { throw ComponentAdapterError.failed }
                return GA4Sample.response(body)
            }
            await #expect(throws: ComponentAdapterError.denied) { try await api.execute() }
        }
        let loop = try GA4Sample.api { _ in GA4Sample.response(#"{"nextPageToken":"x"}"#) }
        await #expect(throws: ServiceTransportError.pagination) { try await loop.execute() }
        for body in [#"{"accountSummaries":[],"accountSummaries":[]}"#, #"{"error":{"code":400}}"#] {
            let api = try GA4Sample.api { _ in GA4Sample.response(body) }
            await #expect(throws: ComponentAdapterError.invalid) { try await api.execute() }
        }
    }

    @Test func transientFailuresAndRevocation() async throws {
        for status in [429, 503] {
            let value = try await GA4Sample.api { _ in GA4Sample.response("not public", status: status) }.execute()
            #expect(value["retryAfter"] == .int(45))
            #expect(value["status"] == .string("rateLimited"))
            #expect(value["items"] == .array([]))
        }
        for failure in [ServiceTransportError.connection, .timeout] {
            let value = try await GA4Sample.api { _ in throw failure }.execute()
            #expect(value["status"] == .string("offline"))
        }
        for status in [401, 403] {
            let api = try GA4Sample.api { _ in GA4Sample.response("not public", status: status) }
            await #expect(throws: ComponentAdapterError.denied) { try await api.execute() }
        }
    }
}
