import AidesCore
import Foundation

extension TraktAPI {
    /// Stable keys always include the namespace. A season number of zero is
    /// intentional. Never use an episode number as an episode's Trakt ID.
    struct Target {
        let kind: String
        let path: [String]
        let key: String

        init(_ value: String) throws {
            let parts = value.components(separatedBy: ":")
            guard parts.count >= 2 else { throw invalid }
            kind = parts[0]
            key = value
            _ = try number(parts[1])
            if parts.count == 2 && ["movie","show"].contains(kind) {
                path = [kind + "s", parts[1]]
            } else {
                guard parts.count == 4, kind == "episode" else { throw invalid }
                _ = try number(parts[2], range: 0...9999)
                _ = try number(parts[3], range: 1...99999)
                path = ["shows",parts[1],"seasons",parts[2],"episodes",parts[3]]
            }
        }
    }

    static func media(_ item: CJ, kind: String, show: String? = nil) throws -> [String:CJ] {
        let id = try id(item)
        var fields: [String:CJ] = ["id": .string(id), "key": .string(kind + ":" + id)]
        if kind == "episode" {
            guard let show, let season = item["season"]?.intValue, let n = item["number"]?.intValue,
                  (0...9999).contains(season), (1...99999).contains(n) else { throw invalid }
            fields["key"] = .string("episode:\(show):\(season):\(n)")
            fields["episode"] = .string("S\(season) E\(n)")
        }
        guard let title = item["title"]?.stringValue ?? fields["episode"]?.stringValue, !title.isEmpty else {
            throw invalid
        }
        fields["title"] = .string(String(title.prefix(180)))
        if let year = item["year"]?.intValue { fields["year"] = .int(year) }
        if let minutes = item["runtime"]?.intValue, minutes > 0 { fields["minutes"] = .int(minutes) }
        if let date = item["first_aired"]?.stringValue {
            _ = try instant(date)
            fields["air"] = .string(date)
        }
        return fields
    }

    /// The settings object carries the private UUID. A list embeds only the
    /// owner's numeric Trakt ID. Compare it to the same live settings record.
    private func owned(_ list: CJ, settings: CJ) throws -> Bool {
        guard let owner = list["user"], owner["deleted"] == .bool(false),
              let user = settings["user"] else { throw ComponentAdapterError.denied }
        return try Self.id(owner) == Self.id(user)
    }

    private func listPath(_ list: String, kind: String, settings: CJ) async throws -> [String] {
        guard !list.isEmpty else { return ["sync","watchlist",kind + "s"] }
        _ = try Self.number(list)
        let root = ["users","me","lists",list]
        let record = try await get(root)
        guard try Self.id(record) == list, try owned(record, settings: settings)
        else { throw ComponentAdapterError.denied }
        return root + ["items", kind]
    }

    func read(_ operation: String, _ input: CJ, caller: String) async throws -> CJ {
        let current = try await settings()
        let kind = input["kind"]?.stringValue ?? "movie"
        let number = try Self.number(input["page"]?.stringValue ?? "1", range: 1...9999)
        guard ["movie","show","episode"].contains(kind) else { throw Self.invalid }
        if operation == "limits" {
            var row: [String:CJ] = [:]
            if let vip = current["user"]?["vip"]?.boolValue { row["vip"] = .bool(vip) }
            if let cap = current["limits"]?["watchlist"]?["item_count"]?.intValue { row["capacity"] = .int(cap) }
            if let cap = current["limits"]?["list"]?["count"]?.intValue { row["listLimit"] = .int(cap) }
            return Self.result([.object(row)])
        }
        if operation == "detail" {
            let target = try Target(input.field("query"))
            return Self.result([.object(try await detail(target))])
        }
        if operation == "episodes" {
            return try await episodes(input, number)
        }
        if operation == "upnext" {
            let response = try await page(["sync","progress","up_next"], number: number,
                limit: caller == "widget" ? 3 : 10)
            return Self.result(try response.rows.map { row in
                guard let show = row["show"], let progress = row["progress"] else { throw Self.invalid }
                var item = try Self.media(show, kind: "show")
                if let next = progress["next_episode"], next != .null {
                    let episode = try Self.media(next, kind: "episode", show: Self.id(show))
                    item["episode"] = episode["episode"]
                    item["name"] = episode["title"]
                    item["nextKey"] = episode["key"]
                    item["air"] = episode["air"]
                } else { item["air"] = nil }
                item["completed"] = progress["completed"]
                item["aired"] = progress["aired"]
                if caller == "widget" { item = item.filter { ["title","episode","name","air"].contains($0.key) } }
                return .object(item)
            }, next: response.next)
        }
        if operation == "lists" {
            let response = try await page(["users","me","lists"], number: number)
            return Self.result(try response.rows.map { row in
                guard try owned(row, settings: current) else { throw ComponentAdapterError.denied }
                return .object(["id": .string(try Self.id(row)), "title": .string(try row.field("name")),
                                "privacy": .string(try row.field("privacy"))])
            }, next: response.next)
        }

        let source: [String]
        var extra = [URLQueryItem](), year: Int?, minutes: Int?
        switch operation {
        case "search":
            let query = try input.field("query").trimmingCharacters(in: .whitespacesAndNewlines)
            guard kind != "episode", (1...160).contains(query.count), !query.contains(where: { $0.isNewline })
            else { throw Self.invalid }
            let escaped = query.map { "+-&|!(){}[]^\"~*?:/\\".contains($0) ? "\\" + String($0) : String($0) }.joined()
            extra = [.init(name:"query", value:escaped)]
            if let value = input["year"]?.stringValue, !value.isEmpty {
                year = try Self.number(value, range: 1800...2200)
            }
            source = ["search",kind]
        case "watchlist": source = ["sync","watchlist",kind + "s"]
        case "ratings": source = ["sync","ratings",kind + "s"]
        case "history":
            guard kind != "show" else { throw Self.invalid }
            source = ["sync","history",kind + "s"]
        case "shortlist":
            guard kind == "movie" else { throw Self.invalid }
            minutes = try Self.number(input["minutes"]?.stringValue, range: 1...600)
            source = try await listPath(input["list"]?.stringValue ?? "", kind: kind, settings: current)
        case "listitems":
            let list = try input.field("query")
            guard !list.isEmpty, kind != "episode" else { throw Self.invalid }
            source = try await listPath(list, kind: kind, settings: current)
        default: throw ComponentAdapterError.denied
        }
        let response = try await page(source, number: number, extra: extra)
        var unknown = 0
        var items = [CJ]()
        for row in response.rows {
            guard row["type"] == .string(kind), let value = row[kind] else { throw Self.invalid }
            var fields = try Self.media(value, kind: kind, show: kind == "episode" ? Self.id(row["show"]) : nil)
            if kind == "episode" { fields["show"] = .string(try row["show"].map { try $0.field("title") } ?? "") }
            if let year, fields["year"] != .int(year) { continue }
            if let minutes {
                guard let runtime = fields["minutes"]?.intValue else { unknown += 1; continue }
                guard runtime <= minutes else { continue }
                if caller == "agent" { fields = fields.filter { ["title","year","minutes"].contains($0.key) } }
            }
            if operation == "ratings" {
                guard let rating = row["rating"]?.intValue, (1...10).contains(rating) else { throw Self.invalid }
                fields["score"] = .int(rating)
            }
            if operation == "history" {
                fields = try play(row, fields)
            }
            items.append(.object(fields))
        }
        return Self.result(items, next: response.next, unknown: minutes == nil ? nil : unknown)
    }

    func episodes(_ input: CJ, _ page: Int) async throws -> CJ {
        let show = try input.field("query")
        _ = try Self.number(show)
        let season = try Self.number(input["season"]?.stringValue, range: 0...9999)
        let data = try await get(["shows",show,"progress","watched"], [
            .init(name:"specials",value:"true"), .init(name:"include_stats",value:"true")
        ])
        guard let seasons = data["seasons"]?.arrayValue else { throw Self.invalid }
        let matches = seasons.filter { $0["number"] == .int(season) }
        guard !matches.isEmpty else { return Self.result([]) }
        guard matches.count == 1, let episodes = matches[0]["episodes"]?.arrayValue else { throw Self.invalid }
        let offset = 20 * (page - 1)
        var seen = Set<Int>()
        let rows: [CJ] = try episodes.dropFirst(offset).prefix(20).map { item in
            guard let n = item["number"]?.intValue, n > 0, seen.insert(n).inserted,
                  let done = item["completed"]?.boolValue else { throw Self.invalid }
            var fields: [String:CJ] = ["episode": .string("S\(season) E\(n)"), "seen": .bool(done),
                                        "key": .string("episode:\(show):\(season):\(n)")]
            if let count = item["stats"]?["play_count"]?.intValue { fields["plays"] = .int(count) }
            if let date = item["last_watched_at"]?.stringValue { fields["watchedAt"] = .string(date) }
            return .object(fields)
        }
        return Self.result(rows, next: episodes.count > offset + 20 ? page + 1 : nil)
    }
}
