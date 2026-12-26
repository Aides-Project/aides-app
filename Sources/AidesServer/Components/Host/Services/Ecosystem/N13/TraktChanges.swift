import AidesCore
import Foundation

extension TraktAPI {
    /// Locate only one target on this account. Fail closed at the scan limit
    /// rather than interpreting an unread page as absence.
    private func lookup(_ collection: String, _ kind: String, _ id: String) async throws -> CJ? {
        var total: Int?, seen = Set<String>()
        for index in 1...12 {
            let result = try await page(["sync",collection,kind + "s"], number: index, limit: 100)
            guard total == nil || result.total == total else { throw Self.conflict }
            total = result.total
            for row in result.rows {
                guard row["type"] == .string(kind) else { throw Self.invalid }
                let current = try Self.id(row[kind])
                guard seen.insert(current).inserted else { throw Self.conflict }
                if current == id { return row }
            }
            if result.next == nil { return nil }
        }
        throw ComponentAdapterError.limit
    }

    func detail(_ target: Target) async throws -> [String:CJ] {
        let value = try await get(target.path, [Self.extended])
        let kind = target.kind, id = try Self.id(value)
        var fields = try Self.media(value, kind: kind, show: target.path[1])
        guard fields["key"] == .string(target.key) else { throw Self.conflict }
        if let overview = value["overview"]?.stringValue { fields["overview"] = .string(String(overview.prefix(1000))) }
        if let release = value["released"]?.stringValue { fields["release"] = .string(release) }
        if let score = value["rating"], case .number = score { fields["community"] = score }
        fields["listed"] = .bool(try await lookup("watchlist", kind, id) != nil)
        if let rating = try await lookup("ratings", kind, id) {
            guard let score = rating["rating"]?.intValue, (1...10).contains(score) else { throw Self.invalid }
            fields["score"] = .int(score)
        }
        if kind != "show" {
            let history = try await page(["sync","history",kind + "s",id], number: 1, limit: 1)
            guard let total = history.total else { throw Self.invalid }
            fields["plays"] = .int(total)
            if let play = history.rows.first {
                guard play["type"] == .string(kind), try Self.id(play[kind]) == id else { throw Self.conflict }
                fields["watchedAt"] = .string(try play.field("watched_at"))
                fields["play"] = .string(try play.field("id"))
            }
        }
        fields["version"] = .string(try stamp(fields))
        return fields
    }

    func play(_ row: CJ, _ fields: [String:CJ]) throws -> [String:CJ] {
        var result = fields
        let date = try row.field("watched_at")
        _ = try Self.instant(date)
        result["watchedAt"] = .string(date)
        result["play"] = .string(try row.field("id"))
        result["version"] = .string(try stamp(result))
        return result
    }

    private func undo(_ target: Target, _ input: CJ) async throws -> CJ {
        let date = try Self.instant(input["watchedAt"]?.stringValue)
        let reference = try input.field("play")
        guard target.kind != "show", let playID = Int64(reference), playID > 0, String(playID) == reference
        else { throw Self.invalid }
        let item = try await get(target.path, [Self.extended])
        let fields = try Self.media(item, kind: target.kind, show: target.path[1])
        guard fields["key"] == .string(target.key), fields["title"] == input["title"] else { throw Self.conflict }
        let path = ["sync","history",target.kind + "s",try Self.id(item)]
        let window = [URLQueryItem(name:"start_at",value:date.addingTimeInterval(-2).ISO8601Format()),
                      URLQueryItem(name:"end_at",value:date.addingTimeInterval(2).ISO8601Format())]
        let before = try await page(path, number: 1, limit: 100, extra: window)
        guard before.next == nil, let row = before.rows.first(where: { $0["id"] == .string(reference) }),
              row["type"] == .string(target.kind), let media = row[target.kind], try Self.id(media) == Self.id(item)
        else { throw Self.conflict }
        var current = try Self.media(media, kind: target.kind, show: target.path[1])
        if target.kind == "episode" {
            guard try Self.id(row["show"]) == target.path[1] else { throw Self.conflict }
            current["show"] = row["show"]?["title"]
        }
        let observed = try play(row, current)
        guard observed["watchedAt"] == input["watchedAt"], observed["version"] == input["version"]
        else { throw Self.conflict }
        let response = try await send(["sync","history","remove"], [], .traktUndo(playID))
        let ack = try Self.decode(response)
        guard ack["deleted"]?[target.kind + "s"] == .int(1) else { throw ComponentAdapterError.unknown }
        let after = try await page(path, number: 1, limit: 100, extra: window)
        let expected = Set(before.rows.compactMap { $0["id"]?.stringValue }).subtracting([reference])
        guard after.next == nil, expected == Set(after.rows.compactMap { $0["id"]?.stringValue })
        else { throw ComponentAdapterError.unknown }
        return Self.result([.object(observed)], status: "removed")
    }

    func write(_ operation: String, _ input: CJ) async throws -> CJ {
        _ = try await settings()
        let target = try Target(input.field("key"))
        if operation == "undo" { return try await undo(target, input) }
        let before = try await detail(target)
        guard before["version"] == input["version"], before["title"] == input["title"] else { throw Self.conflict }
        let id = try Self.number(before["id"]?.stringValue)
        let plural = target.kind + "s"
        var item: [String:CJ] = ["ids": .object(["trakt": .int(id)])]
        let path: [String], expected: String
        switch operation {
        case "add","remove":
            let adding = operation == "add"
            guard before["listed"] == .bool(!adding) else { throw Self.conflict }
            path = adding ? ["sync","watchlist"] : ["sync","watchlist","remove"]
            expected = adding ? "added" : "deleted"
        case "rate":
            let rating = try Self.number(input["score"]?.stringValue, range: 1...10)
            guard before["score"] != .int(rating) else { throw Self.conflict }
            item["rating"] = .int(rating)
            path = ["sync","ratings"]
            expected = "added"
        case "watched":
            guard target.kind != "show", let plays = before["plays"]?.intValue,
                  input["mode"] == .string(plays == 0 ? "first" : "rewatch") else { throw Self.conflict }
            if target.kind == "episode" {
                guard try Self.instant(before["air"]?.stringValue) <= now else { throw ComponentAdapterError.denied }
            } else {
                guard let day = before["release"]?.stringValue, day.count == 10,
                      try Self.instant(day + "T00:00:00Z") <= now else { throw ComponentAdapterError.denied }
            }
            if let last = before["watchedAt"]?.stringValue {
                guard try now.timeIntervalSince(Self.instant(last)) >= 60 else { throw Self.conflict }
            }
            item["watched_at"] = .string(now.ISO8601Format())
            path = ["sync","history"]
            expected = "added"
        default: throw ComponentAdapterError.denied
        }
        let body = CJ.object([plural: .array([.object(item)])])
        let ack = try Self.decode(await send(path, [], .post(body)))
        guard ack[expected]?[plural] == .int(1),
              ack["not_found"]?.objectValue?.values.allSatisfy({ $0 == .array([]) }) == true else {
            throw ComponentAdapterError.unknown
        }
        let after = try await detail(target)
        guard after["id"] == before["id"] else { throw ComponentAdapterError.unknown }
        switch operation {
        case "add","remove":
            guard after["listed"] == .bool(operation == "add") else { throw ComponentAdapterError.unknown }
        case "rate":
            guard after["score"] == item["rating"] else { throw ComponentAdapterError.unknown }
        default:
            guard let prior = before["plays"]?.intValue, after["plays"] == .int(prior + 1),
                  after["play"] != before["play"],
                  try Self.instant(after["watchedAt"]?.stringValue).ISO8601Format() == now.ISO8601Format()
            else { throw ComponentAdapterError.unknown }
        }
        return Self.result([.object(after)], status: "verified")
    }
}
