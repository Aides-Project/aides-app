import AidesCore
import Foundation

/// Metadata exists only during an authorized refresh. No message identifier,
/// text or row is retained by the widget projection.
struct MailStatistics: Sendable {
    enum Metric: String, CaseIterable, Sendable {
        case important, pending, today
        var scope: String { "mail." + rawValue }
    }

    struct Item: Sendable {
        let starred: Bool
        let unread: Bool
        let received: Date

        static func timestamp(_ value: String) throws -> Date {
            guard value.utf8.count <= 64, value.hasSuffix("Z") else { throw ComponentAdapterError.invalid }
            let format = ISO8601DateFormatter()
            if let date = format.date(from:value) { return date }
            format.formatOptions.insert(.withFractionalSeconds)
            guard let date = format.date(from:value) else { throw ComponentAdapterError.invalid }
            return date
        }
    }

    let metrics: Set<Metric>
    let zone: TimeZone

    static func selected(scopes: Set<String>, operations: Set<String>) -> Set<Metric> {
        guard scopes.isSuperset(of:["mail.list","mail.sync"]), operations.contains("refresh") else { return [] }
        return Set(Metric.allCases.filter { scopes.contains($0.scope) && operations.contains($0.rawValue) })
    }

    static func plan(_ session: ServiceSession) async throws -> Self? {
        let request = session.request
        let account = try session.principal()
        let metrics = selected(scopes:account.scopes,operations:Set(request.settings["operations"]?.strings ?? []))
        guard !metrics.isEmpty else { return nil }
        let state = await request.store.snapshot()
        guard session.route.operation == "refresh", request.caller == "automation",
              account.declaration == session.route.profile, account.entry == account.declaration,
              let budget = SyncBudget.current,
              let rule = try? state.ownedRule(budget.rule,event:request.id), rule.binding == request.binding.id,
              let zone = TimeZone(identifier:rule.timeZone),
              let operations = state.installed?[request.binding.component]?.definition(request.binding)?["operations"]?.list
        else { throw ComponentAdapterError.denied }
        let permitted = metrics.filter { metric in
            operations.contains { op in
                op["id"] == .string(metric.rawValue) && op["connection"] == .string(account.declaration)
                && op["execution"]?["profile"]?["id"] == .string(account.declaration)
                && op["execution"]?["adapter"] == .string("host") && op["execution"]?["capability"] == .string("service")
                && op["execution"]?["action"] == .string("read") && HostContract.permits(op,"widget")
            }
        }
        return permitted.isEmpty ? nil : Self(metrics:permitted,zone:zone)
    }

    func changes(_ items: [Item], partial: Bool, at date: Date = .now) throws -> [SyncChange] {
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = zone
        guard items.count <= 50, let day = calendar.dateInterval(of:.day,for:date) else {
            throw ComponentAdapterError.invalid
        }
        return metrics.map { metric in
            let count = items.filter { item in
                switch metric {
                case .important: item.starred
                case .pending: item.starred && item.unread
                case .today: item.received >= day.start && item.received < day.end
                }
            }.count
            var value: [String:CJ] = ["count":.int(count),"partial":.bool(partial)]
            if metric == .today {
                value["start"] = .int(Int(day.start.timeIntervalSince1970))
                value["end"] = .int(Int(day.end.timeIntervalSince1970))
            }
            return .upsert(metric.scope,.object(value))
        }
    }
}

/// Separate read routes cannot initiate a provider connection. Their source
/// is the exact H5 round that produced the public unread count.
enum MailStatisticsService: ServiceAdapter {
    static let routes: [ServiceRoute] = (FastmailService.routes + OutlookService.routes + IMAPService.routes)
        .filter { $0.operation == "snapshot" }
        .flatMap { base in
            MailStatistics.Metric.allCases.map { metric in
                ServiceRoute(profile:base.profile,operation:metric.rawValue,action:"read",origin:base.origin,
                    endpoint:base.endpoint,methods:base.methods,scopes:base.scopes.union([metric.scope]),
                    callers:["widget"],inputs:[],requiresResource:false)
            }
        }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal()
        guard account.entry == account.declaration, account.declaration == session.route.profile,
              session.request.selector == nil, session.request.input == .object([:]),
              let metric = MailStatistics.Metric(rawValue:session.route.operation),
              MailStatistics.selected(scopes:account.scopes,
                operations:Set(session.request.settings["operations"]?.strings ?? [])).contains(metric)
        else { throw ComponentAdapterError.denied }
        let version: String
        switch account.declaration {
        case "fastmail": version = FastmailReader.queryVersion
        case "outlook": version = OutlookMail.syncVersion
        case "imap","icloud":
            _ = try IMAPClient.endpoint(account)
            version = IMAPReader.syncVersion
        default: throw ComponentAdapterError.denied
        }
        let cached = try await session.cachedSync(operation:"refresh",input:.object([:]),queryVersion:version) { result, rows in
            guard let value = rows[metric.scope], let updated = result["updated"] else { return .null }
            return .object(["value":value,"updated":updated])
        }
        return projection(cached,metric:metric)
    }

    static func projection(_ cached: SyncSnapshot?, metric: MailStatistics.Metric, now: Date = .now) -> CJ {
        let empty = CJ.object(["status":.string("empty")])
        guard let cached, let value = cached.result["value"], let count = value["count"]?.intValue,
              (0...50).contains(count), let partial = value["partial"]?.boolValue,
              let updated = cached.result["updated"]?.stringValue else { return empty }
        var stale = cached.stale
        if metric == .today {
            guard let start = value["start"]?.intValue, let end = value["end"]?.intValue,
                  start < end else { return empty }
            stale = stale || !(start..<end).contains(Int(now.timeIntervalSince1970))
            if !stale { WidgetReadTiming.today(ending: end) }
        }
        return .object(["status":.string(partial ? "partial":"ok"), "count":.int(count),
                        "stale":.bool(stale), "updated":.string(updated)])
    }
}
