import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor HealthWireReplay {
    private(set) var tokens = [String]()
    private var revoked = false
    func revoke() { revoked = true }
    func check() throws { if revoked { throw ComponentAdapterError.denied } }
    func record(_ query: [URLQueryItem]) {
        tokens.append(query.first { $0.name == "pageToken" }?.value ?? "-")
    }
}

struct GroupS10bWireTests {
    private let sleep = """
    {"dataPointName":"users/42/dataTypes/sleep/dataPoints/14","sleep":{
        "interval":{"startTime":"2026-03-02T22:00:00Z","startUtcOffset":"0s","endTime":"2026-03-03T05:00:00Z","endUtcOffset":"0s"},
        "summary":{"minutesAsleep":"380"},"notes":"omitted","user":"omitted"}}
    """

    private func response(_ body: String, status: Int = 200) -> ServiceResponse {
        ServiceResponse(status: status, headers: ["content-type":"application/json","retry-after":"90"], body: Data(body.utf8))
    }

    @Test func reconcileDuplicateAcrossPagesAndEmptyIntermediatePage() async throws {
        let replay = HealthWireReplay()
        let api = GoogleHealthAPI(selection: try GoogleHealthFixture.select(), generation: UUID(), backoff: HealthBackoff(),
                                  check: { try await replay.check() }) { path,query,limit in
            #expect(path == ["v4","users","me","dataTypes","sleep","dataPoints:reconcile"])
            #expect(limit == 4 << 20)
            #expect(query.contains(.init(name: "dataSourceFamily", value: "users/me/dataSourceFamilies/google-wearables")))
            await replay.record(query)
            switch query.first(where: { $0.name == "pageToken" })?.value {
            case nil: return response(#"{"dataPoints":[\#(sleep)],"nextPageToken":"two="}"#)
            case "two=": return response(#"{"nextPageToken":"three"}"#)
            default: return response(#"{"dataPoints":[\#(sleep)]}"#)
            }
        }
        let reply = try await api.read()
        let tokens = await replay.tokens
        #expect(tokens == ["-","two=","three"])
        #expect(reply["status"] == .string("ok") && reply["source"] == .string("Google Health"))
        #expect(reply["items"]?.list.count == 1 && reply["items"]?.list.first?["asleepSeconds"] == .int(22_800))
    }

    @Test func revokeInFlightAndForbidFurtherQueries() async throws {
        let replay = HealthWireReplay()
        let api = GoogleHealthAPI(selection: try GoogleHealthFixture.select(), generation: UUID(), backoff: HealthBackoff(),
                                  check: { try await replay.check() }) { _,query,_ in
            await replay.record(query)
            await replay.revoke()
            return response(#"{"dataPoints":[\#(sleep)],"nextPageToken":"again"}"#)
        }
        await #expect(throws: ComponentAdapterError.denied) { try await api.read() }
        await #expect(throws: ComponentAdapterError.denied) { try await api.read() }
        let requests = await replay.tokens
        #expect(requests.count == 1)
    }

    @Test func partialOnTimeoutButDiscardAllOnAuthorizationLoss() async throws {
        for code in [401,403,408] {
            let api = GoogleHealthAPI(selection: try GoogleHealthFixture.select(), generation: UUID(),
                                      backoff: HealthBackoff(), check: {}) { _,query,_ in
                if !query.contains(where: { $0.name == "pageToken" }) {
                    return response(#"{"dataPoints":[\#(sleep)],"nextPageToken":"more"}"#)
                }
                if code == 408 { throw ServiceTransportError.timeout }
                return response("omitted",status:code)
            }
            if code == 408 {
                let result = try await api.read()
                #expect(result["status"] == .string("partial") && result["items"]?.list.count == 1)
            } else {
                await #expect(throws: ComponentAdapterError.denied) { try await api.read() }
            }
        }
    }

    @Test func rateLimitIsolatedAndOfflineRecovers() async throws {
        let replay = HealthWireReplay()
        let backoff = HealthBackoff(), generation = UUID()
        let selection = try GoogleHealthFixture.select(.weight)
        let api = GoogleHealthAPI(selection: selection, generation: generation, backoff: backoff, check: {}) { path,query,_ in
            #expect(path == ["v4","users","me","dataTypes","weight","dataPoints"])
            #expect(!query.contains(where: { $0.name == "dataSourceFamily" }))
            await replay.record(query)
            return response("omitted", status: 429)
        }
        let first = try await api.read(), next = try await api.read()
        let requests = await replay.tokens
        #expect(requests.count == 1 && first["retryAfter"] == .int(90))
        #expect(next["status"] == .string("rateLimited") && next["items"] == .array([]))
        #expect(await backoff.wait(UUID()) == nil)
        #expect(await backoff.wait(generation, now: .now + .seconds(91)) == nil)
        let down = GoogleHealthAPI(selection: selection, generation: generation, backoff: backoff, check: {}) { _,_,_ in
            throw ServiceTransportError.connection
        }
        let up = GoogleHealthAPI(selection: selection, generation: generation, backoff: backoff, check: {}) { _,_,_ in response("{}") }
        #expect(try await down.read()["status"] == .string("offline"))
        #expect(try await up.read()["status"] == .string("empty"))
    }

    @Test func rejectCursorCyclesInvalidPagesAndScopeEscapes() async throws {
        let selection = try GoogleHealthFixture.select()
        for body in [#"{"nextPageToken":"same"}"#, #"{"nextPageToken":"https://example.invalid"}"#] {
            let api = GoogleHealthAPI(selection: selection, generation: UUID(), backoff: HealthBackoff(), check: {}) { _,_,_ in response(body) }
            await #expect(throws: ServiceTransportError.pagination) { try await api.read() }
        }
        for body in [#"{"dataPoints":false}"#,#"{"dataPoints":[],"error":{}}"#,#"{"dataPoints":[],"dataPoints":[]}"#,
                     #"{"nextPageToken":0}"#,sleep.replacingOccurrences(of: "03-03", with: "03-31").wrappedHealthPage] {
            let api = GoogleHealthAPI(selection: selection, generation: UUID(), backoff: HealthBackoff(), check: {}) { _,_,_ in response(body) }
            await #expect(throws: ComponentAdapterError.invalid) { try await api.read() }
        }
    }
}

private extension String {
    var wrappedHealthPage: String { #"{"dataPoints":[\#(self)]}"# }
}
