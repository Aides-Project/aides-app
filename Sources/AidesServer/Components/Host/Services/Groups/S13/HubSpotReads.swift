import AidesCore
import Foundation

extension HubSpotCRM {
    func run() async throws -> CJ {
        let access = try await Access(read(.schema, [:]))
        if scope.operation == .due { return try await due(access) }
        if scope.operation == .pipelines { return try scope.result(access.pipelines()) }
        guard let pipeline = scope.pipeline else { throw ComponentAdapterError.invalid }
        let stages = try access.stages(pipeline)
        if let stage = scope.stage, !stages.contains(where: { $0["id"] == .string(stage) }) {
            throw ComponentAdapterError.denied
        }
        if scope.operation == .stages { return try scope.result(stages) }
        if let deal = scope.deal {
            try await checkDeal(deal, pipeline: pipeline)
            let output = try await related(access, deal: deal)
            // Refuse to present associations after a concurrent pipeline move.
            try await checkDeal(deal, pipeline: pipeline)
            return output
        }
        return try await deals(access, pipeline: pipeline, stages: stages)
    }

    private func deals(_ access: Access, pipeline: String, stages: [CJ]) async throws -> CJ {
        let follow = scope.operation == .followup
        let full = activityChecks && access.full("deals") && access.full("tasks") &&
            Self.activities.allSatisfy(access.full)
        var fields = ["dealname", "pipeline", "dealstage", "hubspot_owner_id", "closedate", "hs_lastmodifieddate"]
        var filters = [Self.filter("pipeline", "EQ", pipeline)]
        if let stage = scope.stage { filters.append(Self.filter("dealstage", "EQ", stage)) }
        if let owner = scope.owner { filters.append(Self.filter("hubspot_owner_id", "EQ", owner)) }
        if let period = scope.period {
            filters.append(Self.filter("closedate", "GTE", Self.milliseconds(period.start)))
            filters.append(Self.filter("closedate", "LT", Self.milliseconds(period.end)))
        }
        if follow {
            fields.append("hs_is_closed")
            if full { fields.append("notes_next_activity_date") }
            filters.append(Self.filter("hs_is_closed", "EQ", "false"))
        }
        let page = try await search("deals", fields: fields, filters: filters, page: scope.page, limit: follow ? 4 : 20)
        var output = [CJ]()
        var partial = page.partial || !access.full("deals")
        for row in page.rows {
            let id = try Self.id(row)
            guard let data = row["properties"], let stage = data["dealstage"]?.stringValue,
                  scope.stage == nil || scope.stage == stage,
                  let name = stages.first(where: { $0["id"] == .string(stage) })?["title"],
                  scope.owner == nil || scope.owner == data["hubspot_owner_id"]?.stringValue
            else { throw ComponentAdapterError.denied }
            var item: [String: CJ] = [
                "id": .string(id), "title": .string(try Self.label(data["dealname"]) ?? id),
                "pipeline": .string(pipeline), "stage": .string(stage), "stageTitle": name,
                "url": link(type: "0-3", id: id)
            ]
            try Self.owner(data, into: &item)
            let close = try Self.date(data["closedate"])
            if let period = scope.period {
                guard let close, close >= period.start, close < period.end else { throw ComponentAdapterError.denied }
            }
            if let close { item["close"] = .string(close.ISO8601Format()) }
            if let updated = try Self.date(data["hs_lastmodifieddate"]) { item["updated"] = .string(updated.ISO8601Format()) }
            if follow {
                guard data["hs_is_closed"] == .string("false") || data["hs_is_closed"] == .bool(false)
                else { throw ComponentAdapterError.denied }
                // An omitted property, filtered activity history, or incomplete
                // response cannot prove a next action is missing.
                let next = data["notes_next_activity_date"]
                var unknown = !full || page.partial || next == nil || next == .string("")
                if !unknown {
                    if try Self.date(next) != nil { continue }
                    let tasks = try await pending(deal: id, probe: true)
                    if !tasks.rows.isEmpty { continue }
                    unknown = tasks.partial || tasks.more
                }
                item["followup"] = .string(unknown ? "unknown" : "review")
                partial = partial || unknown
            }
            output.append(.object(item))
        }
        return try scope.result(output, status: partial ? "partial" : nil, more: page.more)
    }

    private static func owner(_ data: CJ, into item: inout [String: CJ]) throws {
        if let owner = data["hubspot_owner_id"], owner != .null, owner != .string("") {
            guard let id = owner.stringValue, HubSpotScope.record(id) else { throw ComponentAdapterError.invalid }
            item["owner"] = owner
        }
    }

    private func related(_ access: Access, deal: String) async throws -> CJ {
        if scope.operation == .activities { return try await recent(access, deal: deal) }
        let type = scope.operation.rawValue
        guard access.canRead(type) else { return try scope.result([], status: "unknown") }
        let page: Page
        if type == "contacts" {
            page = try await search(type, fields: ["firstname", "lastname"], filters: [], deal: deal, page: scope.page)
        } else {
            page = try await pending(deal: deal)
        }
        let items: [CJ] = try page.rows.map { row in
            let id = try Self.id(row)
            guard let data = row["properties"] else { throw ComponentAdapterError.invalid }
            var item: [String: CJ] = ["id": .string(id)]
            if type == "contacts" {
                let parts = try ["firstname", "lastname"].compactMap { try Self.label(data[$0]) }
                item["title"] = .string(parts.isEmpty ? id : parts.joined(separator: " "))
                item["url"] = link(type: "0-1", id: id)
            } else {
                try Self.owner(data, into: &item)
                item["state"] = data["hs_task_status"]
                if let due = try Self.date(data["hs_timestamp"]) { item["due"] = .string(due.ISO8601Format()) }
            }
            return .object(item)
        }
        let partial = !access.full(type) || page.partial
        return try scope.result(items, status: partial ? "partial" : nil, more: page.more)
    }

    private func recent(_ access: Access, deal: String) async throws -> CJ {
        let allowed = Self.activities.filter(access.canRead)
        if allowed.isEmpty { return try scope.result([], status: "unknown") }
        var partial = !Self.activities.allSatisfy(access.full)
        var items: [CJ] = []
        for type in allowed {
            let page = try await search(type, fields: ["hs_timestamp"],
                filters: [Self.filter("hs_timestamp", "LTE", Self.milliseconds(scope.now))],
                deal: deal, sort: "hs_timestamp", descending: true, limit: 12)
            partial = partial || page.more || page.partial
            for row in page.rows {
                guard let date = try Self.date(row["properties"]?["hs_timestamp"]), date <= scope.now
                else { throw ComponentAdapterError.invalid }
                items.append(.object(["id": .string(try Self.id(row)), "kind": .string(type),
                                      "at": .string(date.ISO8601Format())]))
            }
        }
        items.sort { ($0["at"]?.text ?? "") > ($1["at"]?.text ?? "") }
        return try scope.result(Array(items.prefix(12)), status: partial || items.count > 12 ? "partial" : nil)
    }

    private func pending(deal: String?, probe: Bool = false) async throws -> Page {
        let due = deal == nil
        var filters = [Self.filter("hs_task_status", "NEQ", "COMPLETED")]
        if due { filters.append(Self.filter("hs_timestamp", "LTE", Self.milliseconds(scope.now))) }
        var fields = ["hs_task_status"]
        if !probe { fields.append("hs_timestamp") }
        if !probe && !due { fields.append("hubspot_owner_id") }
        let result = try await search("tasks", fields: fields, filters: filters, deal: deal,
            page: probe ? 1 : scope.page, limit: probe ? 1 : due ? 100 : 20)
        for row in result.rows {
            guard let data = row["properties"], let status = data["hs_task_status"]?.stringValue,
                  ["NOT_STARTED", "IN_PROGRESS", "WAITING", "DEFERRED"].contains(status)
            else { throw ComponentAdapterError.invalid }
            if due {
                guard let date = try Self.date(data["hs_timestamp"]), date <= scope.now
                else { throw ComponentAdapterError.denied }
            }
        }
        return result
    }

    private func due(_ access: Access) async throws -> CJ {
        guard access.canRead("tasks") else { return try scope.result([], status: "unknown") }
        // Count only rows whose state and due date were actually verified.
        // A provider's reported total alone is not evidence of visibility.
        let batch = try await pending(deal: nil)
        let partial = batch.more || batch.partial || !access.full("tasks")
        return try scope.result([.object(["count": .int(batch.rows.count)])], status: partial ? "partial" : "ok")
    }
}
