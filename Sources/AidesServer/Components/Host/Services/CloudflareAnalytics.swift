import AidesCore
import Foundation

extension CloudflareAPI {
    static let analyticsRoutes: [ServiceRoute] = [
        CloudflareService.route("traffic", ["zone.read","analytics.read"], inputs:["days"], widget:true),
        CloudflareService.route("security", ["zone.read","analytics.read"], inputs:["days"]),
        CloudflareService.route("workerstats", ["account.read","analytics.read"], inputs:["days"], widget:true),
        CloudflareService.route("usage", ["account.read","r2.read","analytics.read"]),
        CloudflareService.route("refresh", ["analytics.read"], action:"refresh")
    ]

    // Each request covers at most 24 hours. Older intervals may be unavailable
    // even if the latest one succeeds. Never treat an empty response as zero.
    private enum Metric: String {
        case traffic = "httpRequestsAdaptiveGroups"
        case security = "firewallEventsAdaptiveGroups"
        case workers = "workersInvocationsAdaptive"
        case usage = "r2StorageAdaptiveGroups"

        var accountLevel: Bool { self == .workers || self == .usage }

        var query: StaticString {
            switch self {
            case .traffic:
                """
                query ($tag:string!, $start:Time!, $end:Time!, $source:string!) {
                    viewer { zones(filter:{zoneTag:$tag}) { zoneTag
                        httpRequestsAdaptiveGroups(limit:1000,filter:{
                            datetime_geq:$start,datetime_lt:$end,requestSource:$source
                        }) { count sum { edgeResponseBytes } dimensions { edgeResponseStatus cacheStatus } }
                    } }
                }
                """
            case .security:
                """
                query ($tag:string!, $start:Time!, $end:Time!) {
                    viewer { zones(filter:{zoneTag:$tag}) { zoneTag
                        firewallEventsAdaptiveGroups(limit:1,filter:{datetime_geq:$start,datetime_lt:$end}) { count }
                    } }
                }
                """
            case .workers:
                """
                query ($tag:string!, $start:Time!, $end:Time!, $name:string!) {
                    viewer { accounts(filter:{accountTag:$tag}) { accountTag
                        workersInvocationsAdaptive(limit:1,filter:{datetime_geq:$start,datetime_lt:$end,scriptName:$name}) {
                            sum { requests errors }
                        }
                    } }
                }
                """
            case .usage:
                """
                query ($tag:string!, $start:Time!, $end:Time!, $name:string!) {
                    viewer { accounts(filter:{accountTag:$tag}) { accountTag
                        r2StorageAdaptiveGroups(limit:1,orderBy:[datetime_DESC],
                            filter:{datetime_geq:$start,datetime_lt:$end,bucketName:$name}) {
                            max { objectCount payloadSize metadataSize } dimensions { datetime }
                        }
                    } }
                }
                """
            }
        }
    }

    private struct ReportedQueryError: Error {}

    private func measure(_ metric: Metric, start: String, end: String) async throws -> [String:Double] {
        let tag = metric.accountLevel ? account : zoneID
        var vars: [String:CJ] = ["tag":.string(tag),"start":.string(start),"end":.string(end)]
        if metric == .traffic { vars["source"] = .string("eyeball") }
        if metric.accountLevel { vars["name"] = .string(try selected(metric == .usage ? "r2" : "worker")) }
        let command = ServiceCommand.graphql(metric.query,variables:.object(vars))
        let body = try checked(await session.send(command,path:["graphql"]))
        if let errors = body["errors"], errors != .null && errors.arrayValue != [] {
            // checked() handles HTTP denials and throttling. A GraphQL error
            // alone identifies neither the cause nor a usable partial result.
            throw ReportedQueryError()
        }
        let parents = body["data"]?["viewer"]?[metric.accountLevel ? "accounts" : "zones"]?.list ?? []
        guard parents.count == 1, let parent = parents.first,
              parent[metric.accountLevel ? "accountTag" : "zoneTag"] == .string(tag)
        else { throw ComponentAdapterError.denied }
        guard let groups = parent[metric.rawValue]?.arrayValue,
              metric == .traffic ? groups.count < 1000 : groups.count <= 1 else { throw CloudflareIssue("unavailable") }
        guard let first = groups.first else { throw CloudflareIssue("empty") }
        func amount(_ value: CJ?) throws -> Double {
            guard let number = value?.intValue, (0...9_007_199_254_740_991).contains(number)
            else { throw CloudflareIssue("unavailable") }
            return Double(number)
        }
        switch metric {
        case .traffic:
            var requests = 0.0, hits = 0.0, errors = 0.0, bytes = 0.0
            for group in groups {
                guard let code = group["dimensions"]?["edgeResponseStatus"]?.intValue,
                      let status = group["dimensions"]?["cacheStatus"]?.stringValue
                else { throw CloudflareIssue("unavailable") }
                let count = try amount(group["count"])
                requests += count
                if (500..<600).contains(code) { errors += count }
                if status.lowercased() == "hit" { hits += count }
                bytes += try amount(group["sum"]?["edgeResponseBytes"])
            }
            return ["requests":requests,"errors":errors,"hits":hits,"bytes":bytes]
        case .security: return ["events":try amount(first["count"])]
        case .workers:
            return ["requests":try amount(first["sum"]?["requests"]), "errors":try amount(first["sum"]?["errors"])]
        case .usage:
            return ["objects":try amount(first["max"]?["objectCount"]), "bytes":try amount(first["max"]?["payloadSize"]),
                    "metadataBytes":try amount(first["max"]?["metadataSize"])]
        }
    }

    func analytics(verifiedZone: String? = nil) async throws -> CJ {
        let metric: Metric
        switch operation {
        case "traffic": metric = .traffic
        case "security": metric = .security
        case "workerstats": metric = .workers
        case "usage": metric = .usage
        case "refresh": metric = parts.count == 2 ? .traffic : .workers
        default: throw ComponentAdapterError.denied
        }
        guard try session.principal().scopes.contains(metric.accountLevel ? "account.read" : "zone.read")
        else { throw ComponentAdapterError.denied }
        if metric.accountLevel { try await verifyAccount() }
        if operation == "refresh" {
            return try await session.sync(queryVersion: "cf-day-v1") { _ in
                let snapshot = try await report(metric)
                guard snapshot["status"] == .string("ok") || snapshot["status"] == .string("empty") else {
                    if snapshot["status"] == .string("rateLimited") { throw SyncFailure.rateLimited(seconds:60) }
                    throw ComponentAdapterError.unavailable
                }
                return .page([.upsert("day", snapshot)], next:nil, baseline:nil)
            } project: { rows in
                guard let result = rows["day"] else { throw ComponentAdapterError.invalid }
                return result
            }
        }
        return try await report(metric, verifiedZone: verifiedZone)
    }

    private func report(_ metric: Metric, verifiedZone: String? = nil) async throws -> CJ {
        guard let days = (input["days"] ?? .int(1)).intValue, days == 1 || (days == 7 && session.request.caller != "widget")
        else { throw ComponentAdapterError.invalid }
        func boundary(_ days: Int) -> String { now.addingTimeInterval(-Double(days) * 86400).ISO8601Format() }
        func values(_ counts: [String:Double]) -> [String:CJ] {
            var out = counts.mapValues(CJ.number)
            if let hits = counts["hits"], let n = counts["requests"], n > 0 {
                out["hitRate"] = .number((hits / n * 10000).rounded() / 100)
            }
            out["hits"] = nil
            return out
        }
        var fields: [String:CJ] = ["timezone":.string("UTC"),"start":.string(boundary(days)),
                                  "end":.string(boundary(0)),"sampling":.string("adaptive")]
        var rows: [CJ] = [], issues: [String] = [], totals: [String:Double] = [:]
        var visibleZone = verifiedZone
        func recordGap(_ issue: CloudflareIssue, at start: String) {
            issues.append(issue.status)
            var gap: [String:CJ] = ["date":.string(start)]
            if operation == "traffic" { gap["status"] = .string(issue.status) }
            rows.append(row(start,issue.status,gap))
            if let retry = issue.retry { fields["retryAfter"] = .int(retry) }
        }
        for offset in 0..<days {
            let start = boundary(offset+1)
            do {
                let counts = try await measure(metric,start:start,end:boundary(offset))
                totals.merge(counts,uniquingKeysWith:+)
                var item = values(counts)
                let metrics = item.keys.sorted().map { key in
                    let value = item[key] ?? .null
                    if let n = value.intValue { return "\(key) \(n)" }
                    if case .number(let n) = value { return "\(key) \(n)" }
                    return key
                }
                item["date"] = .string(start)
                rows.append(row(start, ServiceRowText.details(metrics), item))
            } catch is ReportedQueryError {
                // Access may have changed. Do not request any remaining days.
                visibleZone = nil
                recordGap(CloudflareIssue("unavailable"), at:start)
                break
            } catch let issue as CloudflareIssue {
                recordGap(issue, at:start)
                if issue.status == "restricted" { visibleZone = nil }
                if ["rateLimited","restricted"].contains(issue.status) { break }
            }
        }
        let status: String
        if issues.isEmpty {
            status = "ok"
            fields.merge(values(totals),uniquingKeysWith:{ a,_ in a })
        } else if issues.contains("rateLimited") { status = "rateLimited" }
        else if totals.isEmpty && Set(issues).count == 1 { status = issues.first ?? "empty" }
        else { status = "partial" }
        // A late denial can leave the aggregate status partial.
        if let visibleZone, ["ok", "partial", "empty"].contains(status) {
            fields["zone"] = .string(visibleZone)
        }
        fields["source"] = .string(ServiceRowText.qualified("Cloudflare GraphQL", by: metric.rawValue))
        return result(rows.reversed(), status:status, fields:fields)
    }
}
