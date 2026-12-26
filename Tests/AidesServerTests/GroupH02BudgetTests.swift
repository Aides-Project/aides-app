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

extension GroupH02BudgetTests {
    @Test func aniListUsesTheLaterRetryOrReset() {
        let now = Date(timeIntervalSince1970: 1_800_000_000.25)
        func delay(_ status: Int, remaining: String?, retry: String?, reset: String?) -> Int? {
            var headers = [String: String]()
            headers["x-ratelimit-remaining"] = remaining
            headers["retry-after"] = retry
            headers["x-ratelimit-reset"] = reset
            return ServiceResponse(status: status, headers: headers, body: Data()).aniListDelay(now: now)
        }
        #expect(delay(200, remaining: "1", retry: nil, reset: "1800000110") == nil)
        #expect(delay(200, remaining: "0", retry: nil, reset: "1800000110") == 110)
        #expect(delay(200, remaining: "0", retry: nil, reset: nil) == 60)
        #expect(delay(429, remaining: "0", retry: "15", reset: "1800000110") == 110)
        #expect(delay(429, remaining: nil, retry: "120", reset: "1800000110") == 120)
        #expect(delay(429, remaining: nil, retry: nil, reset: "1800000000") == 60)
        #expect(delay(503, remaining: nil, retry: nil, reset: "-1") == 60)
        #expect(delay(429, remaining: "0", retry: "7", reset: String(repeating: "9", count: 100)) == 7)
    }

    @Test func aniListFinalSuccessStopsFurtherDispatch() async throws {
        let budget = ServiceReadBudget()
        let final = ServiceResponse(status: 200, headers: ["x-ratelimit-remaining": "0"], body: Data())
        let result = try await budget.perform(.anilist) { final }
        #expect(result.status == 200)
        await #expect(throws: ComponentAdapterError.unavailable) {
            try await budget.perform(.anilist) {
                Issue.record("another request escaped the exhausted pool")
                return final
            }
        }
        #expect(ServiceReadBudget.Pool.wikimedia.delay(elapsed: .zero, response: final) == .milliseconds(310))
    }
}
