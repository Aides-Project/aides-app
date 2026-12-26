import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor PolarReplay {
    var requests: [[String]] = []
    var disabled = false
    func disable() { disabled = true }
    func check() throws { if disabled { throw ComponentAdapterError.denied } }
    func record(_ path: [String], _ query: [URLQueryItem]) {
        requests.append(path + query.map { $0.name + "=" + ($0.value ?? "") })
    }
    static func response(_ body: String, status: Int = 200, retry: String = "60") -> ServiceResponse {
        ServiceResponse(status: status, headers:["content-type":"application/json","retry-after":retry], body:Data(body.utf8))
    }
}

struct GroupS10aWireTests {
    @Test func queryOnlyAvailableDatesAndDeduplicate() async throws {
        let replay = PolarReplay()
        let range = try PolarSample.request(to:"2025-04-02")
        let api = PolarAPI(selection:range, budget:PolarBudget(), check:{ try await replay.check() }) { path, query, _ in
            await replay.record(path, query)
            if query.count == 3 {
                return PolarReplay.response("""
                {"nightSleeps":[{"sleepDate":"2025-03-09","sleepResult":{"hypnogram":{
                "sleepStart":"2025-03-08T23:00:00-05:00","sleepEnd":"2025-03-09T07:00:00-04:00",
                "sleepStateChanges":[{"newState":"SLEEP_STATE_REM","offsetFromStart":"0s"}],"birthday":"excluded"}}}]}
                """)
            }
            if query.first?.value == "2025-03-31" { return PolarReplay.response(#"{"nightSleeps":[]}"#) }
            return PolarReplay.response(#"{"nightSleeps":[{"sleepDate":"2025-03-09"},{"sleepDate":"2025-03-09"}]}"#)
        }
        let output = try await api.read()
        let actual = await replay.requests
        #expect(actual == [
            ["sleeps","from=2025-03-01","to=2025-03-31"],
            ["sleeps","from=2025-03-09","to=2025-03-10","features=sleep-result"],
            ["sleeps","from=2025-03-31","to=2025-04-02"]
        ])
        #expect(output["status"] == .string("ok") && output["source"] == .string("Polar"))
        #expect(output["items"]?.list.count == 1)
        #expect(output["items"]?.list.first?["asleepSeconds"] == .int(25_200))
    }

    @Test func noRetryWhileThrottledThenRecover() async throws {
        let replay = PolarReplay(), budget = PolarBudget()
        let selection = try PolarSample.request("training")
        let api = PolarAPI(selection:selection,budget:budget,check:{}) { path,query,_ in
            await replay.record(path,query)
            return PolarReplay.response("excluded",status:429,retry:"120")
        }
        let first = try await api.read()
        let second = try await api.read()
        #expect(first["status"] == .string("rateLimited") && first["retryAfter"] == .int(120))
        #expect(second["status"] == first["status"] && second["items"]?.list == [])
        let actual = await replay.requests
        #expect(actual == [["training-sessions","list","from=2025-03-01","to=2025-03-31"]])
        try await budget.reserve(now: .now + .seconds(125))
        let recovered = PolarAPI(selection:selection, budget:budget, check:{}) { _,_,_ in
            PolarReplay.response(#"{"trainingSessions":[]}"#)
        }
        let empty = try await recovered.read()
        #expect(empty["status"] == .string("empty"))
    }

    @Test func rejectLateResponseDuringRevocationAndNoFurtherCalls() async throws {
        let replay = PolarReplay()
        let selection = try PolarSample.request()
        let api = PolarAPI(selection:selection,budget:PolarBudget(),check:{ try await replay.check() }) { path,query,_ in
            await replay.record(path,query)
            await replay.disable()
            return PolarReplay.response(#"{"nightSleeps":[{"sleepDate":"2025-03-09"}]}"#)
        }
        await #expect(throws: ComponentAdapterError.denied) { try await api.read() }
        await #expect(throws: ComponentAdapterError.denied) { try await api.read() }
        let actual = await replay.requests
        #expect(actual.count == 1)
    }

    @Test func emptyOfflineDeniedAndPartialAreDistinct() async throws {
        let selection = try PolarSample.request()
        for failure in [ServiceTransportError.timeout, .connection] {
            let api = PolarAPI(selection:selection,budget:PolarBudget(),check:{}) { _,_,_ in throw failure }
            let result = try await api.read()
            #expect(result["status"] == .string("offline"))
        }
        for status in [401,403] {
            let api = PolarAPI(selection:selection,budget:PolarBudget(),check:{}) { _,_,_ in
                PolarReplay.response("excluded", status:status)
            }
            await #expect(throws: ComponentAdapterError.denied) { try await api.read() }
        }
        let stale = PolarAPI(selection:selection,budget:PolarBudget(),check:{}) { _,query,_ in
            PolarReplay.response(query.count == 2 ? #"{"nightSleeps":[{"sleepDate":"2025-03-04"}]}"# : #"{"nightSleeps":[]}"#)
        }
        let missing = try await stale.read()
        #expect(missing["status"] == .string("partial") && missing["items"]?.list == [])
        for body in [#"{"nightSleeps":[{"sleepDate":"2025-03-31"}]}"#, #"{"error":{},"nightSleeps":[]}"#,
                     #"{"nightSleeps":[],"nightSleeps":[]}"#, #"{"nightSleeps":{}}"#, ""] {
            let api = PolarAPI(selection:selection,budget:PolarBudget(),check:{}) { _,_,_ in PolarReplay.response(body) }
            await #expect(throws: ComponentAdapterError.invalid) { try await api.read() }
        }
    }

    @Test func enforceClientQuotaAcrossMetrics() async throws {
        let budget = PolarBudget()
        let now = ContinuousClock.now
        for _ in 0..<3000 { try await budget.reserve(now:now) }
        await #expect(throws: PolarBudget.Wait.self) { try await budget.reserve(now:now) }
        try await budget.reserve(now:now + .seconds(961))
    }

    @Test func readTrainingWithoutHRorExtraFeatures() async throws {
        let replay = PolarReplay()
        let selection = try PolarSample.request("training", from:"2025-01-01", to:"2025-04-01")
        let api = PolarAPI(selection:selection,budget:PolarBudget(),check:{}) { path,query,limit in
            await replay.record(path,query)
            #expect(limit == 2_097_152)
            return PolarReplay.response("""
            {"trainingSessions":[{"identifier":{"id":"fixture"},"startTime":"2025-01-15T11:45:00",
            "modified":"2025-01-16T00:12:00","durationMillis":"600000","distanceMeters":0,
            "sport":{"id":"3"},"hrAvg":122,"note":"private","latitude":2.0,"exercises":[{"durationMillis":600000}]}]}
            """)
        }
        let result = try await api.read()
        let actual = await replay.requests
        #expect(actual == [["training-sessions","list","from=2025-01-01","to=2025-04-01"]])
        #expect(result["items"] == .array([.object([
            "id":.string("fixture"), "date":.string("2025-01-15"), "start":.string("2025-01-15T11:45:00"),
            "modified":.string("2025-01-16T00:12:00"), "durationMillis":.int(600_000),
            "distanceMeters":.int(0), "sport":.string("3")
        ])]))
    }
}
