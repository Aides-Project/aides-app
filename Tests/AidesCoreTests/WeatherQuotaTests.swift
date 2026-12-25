import AidesCore
import Testing

struct WeatherQuotaTests {
    @Test func perProviderRollingLimitsAndRecovery() {
        let start = ContinuousClock.now
        for (provider, minute, hour) in [(WeatherQuota.Provider.apple, 8, 300), (.openMeteo, 60, 360)] {
            let quota = WeatherQuota(provider)
            for i in 0..<hour {
                let time = start + .seconds(60 * (i / minute))
                #expect(quota.reserve(at: time))
                if (i + 1).isMultiple(of: minute) {
                    #expect(!quota.reserve(at: time + .seconds(59)))
                }
            }
            #expect(!quota.reserve(at: start + .seconds(3599)))
            #expect(quota.reserve(at: start + .seconds(3600)))
        }
    }

    @Test func concurrentAttemptsHaveOneBudget() async {
        let quota = WeatherQuota(.apple)
        let start = ContinuousClock.now
        let successes = await withTaskGroup(of: Int.self) { tasks in
            for _ in 0..<32 {
                tasks.addTask { quota.reserve(at: start) ? 1 : 0 }
            }
            var total = 0
            for await count in tasks { total += count }
            return total
        }
        #expect(successes == 8)
        #expect(WeatherQuota(.openMeteo).reserve(at: start))
    }

    @Test func throttleCannotBeShortenedByAConcurrentResponse() {
        let start = ContinuousClock.now
        let quota = WeatherQuota(.openMeteo)
        quota.throttle(seconds: 300, at: start)
        quota.throttle(seconds: nil, at: start + .seconds(1))
        #expect(!quota.reserve(at: start + .seconds(299)))
        #expect(quota.reserve(at: start + .seconds(300)))
    }
}
