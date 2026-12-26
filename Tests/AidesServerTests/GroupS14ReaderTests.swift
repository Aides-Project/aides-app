import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension XeroSample {
    static let connection = "33333333-3333-3333-3333-333333333333"
    static let directory = #"{"tenantName":"Demo","tenantType":"ORGANISATION","tenantId":"\#(tenant)","id":"\#(connection)"}"#
    static func reply(_ body: String, status: Int = 200) -> ServiceResponse {
        .init(status: status, headers: ["content-type": "application/json", "retry-after": "12"], body: Data(body.utf8))
    }
}

struct GroupS14ReaderTests {
    @Test func directoryAndIsolation() async throws {
        let scope = try XeroSample.scope("organisations", tenant: nil)
        let row = XeroSample.directory
        let second = row.replacingOccurrences(of: XeroSample.tenant, with: XeroSample.other)
            .replacingOccurrences(of: XeroSample.connection, with: XeroSample.tenant)
        let reader = XeroReader(scope: scope) { request in
            #expect(request.path == ["connections"])
            #expect(request.headers["xero-tenant-id"] == nil)
            return XeroSample.reply("[\(row),\(second)]")
        }
        let result = try await reader.run { _ in throw ComponentAdapterError.failed }
        #expect(result["items"]?.list.count == 2)
        #expect(result["items"]?.list.first?["id"] == .string(XeroSample.tenant))
        for bad in ["[\(row),\(row)]", #"[],"another":[]"#, "[{}"] {
            let badReader = XeroReader(scope: scope) { _ in XeroSample.reply(bad) }
            await #expect(throws: ComponentAdapterError.invalid) {
                try await badReader.run { _ in throw ComponentAdapterError.failed }
            }
        }
        let empty = XeroReader(scope: scope) { _ in XeroSample.reply("[]") }
        let none = try await empty.run { _ in throw ComponentAdapterError.failed }
        #expect(none["status"] == .string("empty"))
    }

    @Test func noReadAfterDisconnectAndNoRetry() async throws {
        let scope = try XeroSample.scope()
        for (status, expected) in [(200,"disconnected"), (403,"forbidden"), (401,"disconnected"),
                                   (429,"rateLimited"), (503,"rateLimited"), (500,"unavailable")] {
            let reader = XeroReader(scope: scope) { request in
                #expect(request.path == ["connections"])
                return XeroSample.reply("[]", status: status)
            }
            let value = try await reader.run { _ in throw ComponentAdapterError.failed }
            #expect(value["status"] == .string(expected))
            #expect(value["items"] == .array([]))
            if expected == "rateLimited" { #expect(value["retryAfter"] == .int(12)) }
        }
        for failure in [ServiceTransportError.connection, .timeout] {
            let reader = XeroReader(scope: scope) { _ in throw failure }
            let result = try await reader.run { _ in throw ComponentAdapterError.failed }
            #expect(result["status"] == .string("offline"))
        }
    }

    @Test func discardResponseAfterRemoteReconnect() async throws {
        actor Access {
            var allowed = true
            func directory() -> ServiceResponse {
                defer { allowed = false }
                let data = allowed ? XeroSample.directory : XeroSample.directory
                    .replacingOccurrences(of: XeroSample.connection, with: XeroSample.other)
                return XeroSample.reply("[\(data)]")
            }
        }
        let access = Access()
        let reader = XeroReader(scope: try XeroSample.scope()) { _ in await access.directory() }
        let value = try await reader.run { _ in ["items": .array([.string("late")])] }
        #expect(value["status"] == .string("disconnected"))
        #expect(value["items"] == .array([]))
    }
}
