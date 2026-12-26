import AidesCore
import Foundation
import Testing
@testable import AidesServer

private extension GA4Sample {
    static func summary(_ value: String?, extra: String = "") -> String {
        let row = value.map { #","rowCount":1,"rows":[{"metricValues":[{"value":"\#($0)"}]}]"# } ?? ""
        return #"{"metricHeaders":[{"name":"sessions"}],"metadata":{"timeZone":"America/Los_Angeles"\#(extra)}\#(row)}"#
    }

    static func details(_ count: Int = 1, total: Int = 1, organic: Bool = true) -> String {
        let records = (0..<count).map { index in
            let source = organic ? "google / organic" : "example\(index) / referral"
            return #"{"dimensionValues":[{"value":"20260308"},{"value":"\#(source)"}],"metricValues":[{"value":"3"},{"value":"0.725"}]}"#
        }.joined(separator: ",")
        return #"{"dimensionHeaders":[{"name":"date"},{"name":"sessionSourceMedium"}],"metricHeaders":[{"name":"sessions"},{"name":"engagementRate"}],"metadata":{"timeZone":"America/Los_Angeles"},"rowCount":\#(total),"rows":[\#(records)]}"#
    }
}

struct GroupS15aReportTests {
    @Test func googleOrganicAndDomain() async throws {
        let api = try GA4Sample.api("report") { read in
            switch read {
            case .accounts: return GA4Sample.response(GA4Sample.account)
            case .streams(let id, _):
                #expect(id == "2")
                return GA4Sample.response(GA4Sample.web)
            case .report(let id, let payload):
                #expect(id == "2")
                let filter = payload["dimensionFilter"]?["filter"]
                #expect(filter?["fieldName"] == .string("sessionSourceMedium"))
                #expect(filter?["stringFilter"]?["value"] == .string("google / organic"))
                #expect(filter?["stringFilter"]?["matchType"] == .string("EXACT"))
                #expect(filter?["stringFilter"]?["caseSensitive"] == .bool(true))
                let range = payload["dateRanges"]?.list.first
                if payload["dimensions"] != nil {
                    #expect(range?["startDate"] == .string("2026-02-26"))
                    #expect(range?["endDate"] == .string("2026-03-11"))
                    return GA4Sample.response(GA4Sample.details())
                }
                if range?["startDate"] == .string("14daysAgo") {
                    #expect(range?["endDate"] == .string("8daysAgo"))
                    return GA4Sample.response(GA4Sample.summary("2"))
                }
                #expect(range?["startDate"] == .string("2026-03-05"))
                #expect(range?["endDate"] == .string("2026-03-11"))
                return GA4Sample.response(GA4Sample.summary("3"))
            }
        }
        let value = try await api.execute()
        #expect(value["current"] == .int(3))
        #expect(value["delta"] == .int(1))
        #expect(value["changePercent"] == .int(50))
        #expect(value["host"] == .string("www.example.org"))
        #expect(value["items"]?.list.first?["engagementRate"] == .number(0.725))
        #expect(value["status"] == .string("ok"))
    }

    @Test func boundedDetailAndDistinctAggregate() async throws {
        for page in [1, 2] {
            let api = try GA4Sample.api("report", extra: ["page": .int(page), "traffic": .string("all")]) { read in
                switch read {
                case .accounts: return GA4Sample.response(GA4Sample.account)
                case .streams:
                    return GA4Sample.response(GA4Sample.web.replacingOccurrences(of: "www.", with: "user@www."))
                case .report(_, let body):
                    #expect(body["dimensionFilter"] == nil)
                    guard body["dimensions"] != nil else { return GA4Sample.response(GA4Sample.summary("12")) }
                    #expect(body["offset"] == .string(page == 1 ? "0" : "50"))
                    #expect(body["limit"] == .string("50"))
                    return GA4Sample.response(GA4Sample.details(page == 1 ? 50 : 1, total: 51, organic: false))
                }
            }
            let value = try await api.execute()
            #expect(value["current"] == .int(12))
            #expect(value["host"] == nil)
            #expect(value["next"] == (page == 1 ? .int(2) : nil))
            #expect(value["items"]?.list.count == (page == 1 ? 50 : 1))
        }
    }

    @Test func accessChangesDuringReadAndOutOfScopeRows() async throws {
        for body in [GA4Sample.details(2, total: 2), GA4Sample.details(1, total: 2),
                     GA4Sample.details(organic: false), GA4Sample.details().replacingOccurrences(of: "20260308", with: "20260313"),
                     GA4Sample.details().replacingOccurrences(of: "0.725", with: "NaN"),
                     GA4Sample.details().replacingOccurrences(of: "America/Los_Angeles", with: "Asia/Tokyo")] {
            let api = try GA4Sample.api("report") { read in
                switch read {
                case .accounts: return GA4Sample.response(GA4Sample.account)
                case .streams: Issue.record("Invalid detail accepted"); return GA4Sample.response("{}")
                case .report(_, let payload): return GA4Sample.response(payload["dimensions"] == nil ? GA4Sample.summary("1") : body)
                }
            }
            await #expect(throws: ComponentAdapterError.self) { try await api.execute() }
        }
        let revoked = try GA4Sample.api("report") { read in
            switch read {
            case .accounts: return GA4Sample.response(GA4Sample.account)
            case .streams: return GA4Sample.response("revoked", status: 403)
            case .report(_, let payload):
                return GA4Sample.response(payload["dimensions"] == nil ? GA4Sample.summary("1") : GA4Sample.details())
            }
        }
        await #expect(throws: ComponentAdapterError.denied) { try await revoked.execute() }
    }

    @Test func onlyAuthorizedAggregatesAndPartialCoverage() async throws {
        for agent in [true, false] {
            let api = try GA4Sample.api(agent ? "compare" : "report", extra: ["endDate": .string("2026-03-10")], widget: !agent) { read in
                switch read {
                case .accounts: return GA4Sample.response(GA4Sample.account)
                case .streams: throw ComponentAdapterError.denied
                case .report(_, let body):
                    #expect(body["dimensions"] == nil)
                    #expect(body["metrics"] == .array([.object(["name": .string("sessions")])]))
                    if body["dateRanges"]?.list.first?["startDate"] == .string("2026-02-25") {
                        return GA4Sample.response(GA4Sample.summary("0"))
                    }
                    let flags = #","subjectToThresholding":true,"samplingMetadatas":[{"samplesReadCount":"2","samplingSpaceSize":"3"}],"dataLossFromOtherRow":true"#
                    return GA4Sample.response(GA4Sample.summary("8", extra: flags))
                }
            }
            let value = try await api.execute()
            #expect(value["status"] == .string("partial"))
            #expect(value["thresholded"] == .bool(true))
            #expect(value["sampled"] == .bool(true))
            #expect(value["otherRow"] == .bool(true))
            #expect(value["resource"] == (agent ? nil : .string("1/2")))
            #expect(value["delta"] == nil)
            #expect(value["changePercent"] == nil)
            #expect(value["items"] == .array([]))
            #expect(value["host"] == nil)
        }
    }

    @Test func zeroBaselineStillAllowsAnAbsoluteChange() async throws {
        let api = try GA4Sample.api("compare") { read in
            if case .accounts = read { return GA4Sample.response(GA4Sample.account) }
            guard case .report(_, let body) = read else { throw ComponentAdapterError.denied }
            let prior = body["dateRanges"]?.list.first?["startDate"] == .string("14daysAgo")
            return GA4Sample.response(GA4Sample.summary(prior ? "0" : "8"))
        }
        let value = try await api.execute()
        #expect(value["delta"] == .int(8))
        #expect(value["changePercent"] == nil)
        #expect(value["partial"] == .bool(false))
    }

    @Test func emptyAndUnknownAreNotZero() async throws {
        for missingBoth in [true, false] {
            let api = try GA4Sample.api("compare") { read in
                if case .accounts = read { return GA4Sample.response(GA4Sample.account) }
                guard case .report(_, let body) = read else { throw ComponentAdapterError.denied }
                let empty = missingBoth || body["dateRanges"]?.list.first?["startDate"] == .string("14daysAgo")
                return GA4Sample.response(GA4Sample.summary(empty ? nil : "0"))
            }
            let value = try await api.execute()
            #expect(value["status"] == .string(missingBoth ? "empty" : "partial"))
            #expect(value["previous"] == nil)
            #expect(value["current"] == (missingBoth ? nil : .int(0)))
            #expect(value["delta"] == nil)
        }
    }
}

extension GroupS15aReportTests {
    @Test func metricRestrictionsAreNotMissingData() async throws {
        let api = try GA4Sample.api("compare") { read in
            if case .accounts = read { return GA4Sample.response(GA4Sample.account) }
            let active = #","schemaRestrictionResponse":{"activeMetricRestrictions":[{"metricName":"sessions"}]}"#
            return GA4Sample.response(GA4Sample.summary("0", extra: active))
        }
        await #expect(throws: ComponentAdapterError.denied) { try await api.execute() }
        let alternate = try GA4Sample.api("compare") { read in
            if case .accounts = read { return GA4Sample.response(GA4Sample.account) }
            return GA4Sample.response(GA4Sample.summary("1").replacingOccurrences(of: "America/Los_Angeles", with: "Asia/Kolkata"))
        }
        let reply = try await alternate.execute()
        #expect(reply["currentEnd"] == .string("2026-03-12"))
    }
}
