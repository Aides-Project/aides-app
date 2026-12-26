import Foundation
import Testing
@testable import AidesServer

struct GroupH02BudgetTests {
    @Test func sharedRateAndBackoff() throws {
        typealias Pool = ServiceReadBudget.Pool
        for domain in ["www.wikidata.org", "zh.wikipedia.org", "en.wikipedia.org"] {
            #expect(Pool(host: domain, path: "/w/api.php") == .wikimedia)
        }
        #expect(Pool(host: "site.wikipedia.org.invalid", path: "/w/api.php") == nil)
        #expect(Pool.wikimedia.spacing * 200 > .seconds(60))
        #expect(Pool.anilist.spacing * 30 > .seconds(60))
        #expect(Pool.met.spacing * 80 > .seconds(1))
        let slow = Pool.wikimedia.delay(elapsed: .milliseconds(1001), response: nil)
        #expect(slow == .seconds(5))
        for status in [429, 503] {
            for (value, expected) in [("7", 7), ("-1", 5), ("+60", 5), ("", 5), ("0", 5)] {
                let response = ServiceResponse(status: status, headers: ["retry-after": value], body: Data())
                #expect(Pool.met.delay(elapsed: .zero, response: response) == .seconds(expected))
            }
            let future = ServiceResponse(status: status, headers: ["retry-after": "Sun, 06 Nov 2095 08:49:37 GMT"], body: Data())
            #expect((future.retryAfter ?? 0) > 60)
        }
    }

    @Test func rateLimitDoesNotReplayOrCrossPools() async throws {
        let budget = ServiceReadBudget()
        let refusal = ServiceResponse(status: 429, headers: [:], body: Data())
        let first = try await budget.perform(.wikimedia) { refusal }
        #expect(first.status == 429)
        await #expect(throws: ComponentAdapterError.unavailable) {
            try await budget.perform(.wikimedia) {
                Issue.record("request escaped the host cooldown")
                return refusal
            }
        }
        let other = try await budget.perform(.met) { refusal }
        #expect(other.status == 429)
    }

    @Test func noArbitraryDiscoveryPath() async throws {
        for (url, service) in [("https://example.org/tenant", "caldav"), ("https://example.org", "unknown")] {
            let endpoint = try ServiceEndpoint(official: url)
            await #expect(throws: ServiceTransportError.request) {
                try await ServiceTransport().davLookup(endpoint, service: service) { Issue.record("unexpected HTTP") }
            }
        }
    }
}
