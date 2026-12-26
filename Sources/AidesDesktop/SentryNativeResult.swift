import AidesCore
import Foundation

struct SentryNativeQuery: Equatable {
    let resource: String
    var days = 7
    var version = ""
    var page = 1

    static func release(_ text: String) -> Bool {
        text.utf8.count <= 96 &&
            text.wholeMatch(of: /(?:[A-Za-z][A-Za-z0-9.-]{0,31}@)?(?:[0-9a-f]{40}|v?[0-9]{1,6}(?:\.[0-9]{1,6}){1,3}(?:-(?:alpha|beta|rc)(?:\.?[0-9]{1,5})?)?(?:\+[0-9]{1,10})?)/) != nil
    }

    var validVersion: Bool { version.isEmpty || Self.release(version) }

    func input(_ name: String, issue: String? = nil, from result: SentryNativeResult? = nil) -> ComponentJSON? {
        guard SentryNativeAccess.validResource(resource), [1,7,14,30].contains(days) else { return nil }
        var values = ["resource":ComponentJSON.string(resource),"days":.string(String(days))]
        if name == "trend", issue == nil { return .object(values) }
        guard validVersion, (1...20).contains(page) else { return nil }
        values["version"] = .string(version)
        switch name {
        case "issues" where issue == nil: values["page"] = .string(String(page))
        case "detail":
            guard let issue, let result, result.query == self, result.operation == "issues",
                  result.rows.contains(where:{ $0.fieldID == issue }) else { return nil }
            values["id"] = .string(issue)
        default: return nil
        }
        return .object(values)
    }
}

/// Only validated fields can reach SwiftUI. The browser targets are consumed
/// separately by ServiceLinks. Even a malformed response cannot render arbitrary
/// exception strings, source paths, request headers or frame locals.
struct SentryNativeResult {
    let query: SentryNativeQuery
    let operation, status: String
    let rows: [ComponentJSON]
    let start, end, fetched: Date
    let next, retryAfter: Int?

    static func date(_ value: ComponentJSON?) -> Date? {
        guard let text = value?.stringValue, text.utf8.count == 20,
              let date = try? Date(text,strategy:.iso8601), date.ISO8601Format() == text else { return nil }
        return date
    }

    private static func only(_ item: ComponentJSON, _ fields: Set<String>) -> Bool {
        item.objectValue.map { fields.isSuperset(of:$0.keys) } == true
    }

    init?(_ data: ComponentJSON, operation: String, query: SentryNativeQuery, issue: String? = nil) {
        let parts = query.resource.components(separatedBy:"/")
        guard SentryNativeAccess.validResource(query.resource), [1,7,14,30].contains(query.days),
              SentryNativeAccess.fields[operation] != nil,
              Self.only(data,["source","resource","organization","project","environment","days","start",
                              "end","fetched","status","items","frames","next","retryAfter"]),
              data["resource"] == .string(query.resource), data["source"] == .string("sentry"),
              data["organization"] == .string(parts[0]), data["project"] == .string(parts[1]),
              data["environment"] == .string(parts[2]), data["days"]?.intValue == query.days,
              let start = Self.date(data["start"]), let end = Self.date(data["end"]),
              end.timeIntervalSince(start) == Double(query.days * 86400),
              let fetched = Self.date(data["fetched"]), fetched >= end,
              let items = data["items"]?.arrayValue, items.count <= 10,
              let status = data["status"]?.stringValue else { return nil }
        self.query = query
        self.operation = operation
        self.status = status
        self.start = start
        self.end = end
        self.fetched = fetched
        rows = items.map(GroupServiceLinks.removingTargets)
        retryAfter = data["retryAfter"]?.intValue
        if data["retryAfter"] != nil {
            guard status == "rateLimited", let retryAfter, (1...86400).contains(retryAfter) else { return nil }
        }
        if data["next"] != nil {
            guard operation == "issues", query.page < 20, items.count == 10,
                  data["next"] == .string(String(query.page + 1)) else { return nil }
            next = query.page + 1
        } else { next = nil }
        switch status {
        case "offline","forbidden","rateLimited","unavailable","empty":
            guard items.isEmpty, data["frames"] == nil else { return nil }
            return
        case "partial" where items.isEmpty:
            guard data["frames"] == nil else { return nil }
            return
        case "ok","partial": break
        default: return nil
        }
        guard let row = rows.first, operation == "detail" || data["frames"] == nil else { return nil }
        if operation == "trend" {
            guard status == "ok", rows.count == 1, Self.only(items[0],["current","previous","delta"]),
                  let a = row["current"]?.intValue, let b = row["previous"]?.intValue,
                  (0...200).contains(a), (0...200).contains(b), row["delta"]?.intValue == a - b else { return nil }
            return
        }
        guard query.validVersion, (1...20).contains(query.page), Set(rows.map(\.fieldID)).count == rows.count else { return nil }
        var keys: Set<String> = ["id","kind","count","firstSeen","lastSeen","link"]
        if operation == "detail" {
            keys.formUnion(["firstRelease","release","eventDate","association","commit","github","vercel","frames"])
        }
        for item in items {
            guard Self.only(item,keys), item.fieldID.wholeMatch(of:/[1-9][0-9]{0,19}/) != nil,
                  item["link"] == .string("https://sentry.io/organizations/\(parts[0])/issues/\(item.fieldID)/"),
                  ["new","ongoing","regression","unknown"].contains(item.text("kind")),
                  let count = item["count"]?.intValue, (0...9_007_199_254_740_991).contains(count),
                  let first = Self.date(item["firstSeen"]), let last = Self.date(item["lastSeen"]), first <= last
            else { return nil }
        }
        guard operation == "detail" else { return }
        guard items.count == 1, row.fieldID == issue,
              query.version.isEmpty || row["firstRelease"] == .string(query.version),
              let frames = row["frames"]?.arrayValue, frames.count <= 12, data["frames"] == row["frames"],
              frames.enumerated().allSatisfy({ Self.frame($0.element,index:$0.offset + 1) }),
              Self.association(items[0],parts:parts) else { return nil }
        for name in ["release","firstRelease"] where row[name] != nil {
            guard SentryNativeQuery.release(row.text(name)) else { return nil }
        }
        if status == "partial" {
            guard row["eventDate"] == nil, row["release"] == nil, frames.isEmpty else { return nil }
        } else {
            guard let date = Self.date(row["eventDate"]), (start..<end).contains(date) else { return nil }
        }
    }

    private static func frame(_ row: ComponentJSON, index: Int) -> Bool {
        guard only(row,["index","line","column","inApp"]), row["index"]?.intValue == index,
              row["inApp"] == nil || row["inApp"]?.boolValue != nil else { return false }
        for key in ["line","column"] where row[key] != nil {
            guard let value = row[key]?.intValue, ((key == "line" ? 1 : 0)...100_000_000).contains(value) else { return false }
        }
        return true
    }

    private static func association(_ row: ComponentJSON, parts: [String]) -> Bool {
        let sha = row.text("release").components(separatedBy:"@").last ?? ""
        let commit = sha.wholeMatch(of:/[0-9a-f]{40}/) != nil
        guard row["commit"] == (commit ? .string(sha) : nil) else { return false }
        let github = commit && parts.count >= 5
        let deployment = github && parts.count == 9 && parts[8] == sha
        return row.text("association") == (deployment ? "deployment" : github ? "commit" : "none") &&
            row["github"] == (github ? .string("https://github.com/\(parts[3])/\(parts[4])/commit/\(sha)") : nil) &&
            row["vercel"] == (deployment ? .string("https://vercel.com/" + parts[5...7].joined(separator:"/")) : nil)
    }
}
