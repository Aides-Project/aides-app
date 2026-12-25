import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OpenMeteoQuotaTests {
    @Test func aProviderLimitStopsOtherPointsBeforeDeliveryAndLeavesOtherServicesAlone() async throws {
        let quota = WeatherQuota(.openMeteo)
        let root = "https://api.open-meteo.com/v1/forecast?latitude="
        let first = URLRequest(url: try #require(URL(string: root + "10")))
        let other = URLRequest(url: try #require(URL(string: root + "45")))
        let unrelated = URLRequest(url: try #require(URL(string: "https://api.open-meteo.com.example.org/")))
        let result = try await ComponentNetwork.metered(first, quota: quota) { request in
            let url = try #require(request.url)
            return (Data(), try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
                                                        headerFields: ["Retry-After": "600"])))
        }
        #expect(result.1.statusCode == 429)
        await #expect(throws: ComponentAdapterError.limit) {
            try await ComponentNetwork.metered(other, quota: quota) { _ in
                Issue.record("Local throttle must precede transport")
                throw ComponentAdapterError.failed
            }
        }
        let ok = try await ComponentNetwork.metered(unrelated, quota: quota) { request in
            let url = try #require(request.url)
            return (Data(), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        #expect(ok.1.statusCode == 200)
        #expect(!quota.reserve(at: ContinuousClock.now + .seconds(300)))
    }

    @Test func evenFailedForecastsConsumeQuota() async throws {
        let quota = WeatherQuota(.openMeteo)
        let request = URLRequest(url: try #require(URL(string: "https://api.open-meteo.com/v1/forecast")))
        for _ in 0..<60 {
            await #expect(throws: ComponentAdapterError.failed) {
                try await ComponentNetwork.metered(request, quota: quota) { _ in throw ComponentAdapterError.failed }
            }
        }
        #expect(!quota.reserve())
    }
}
