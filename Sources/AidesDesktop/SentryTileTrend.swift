import AidesCore
import Foundation

/// The widget can retain one comparison, never a Sentry event or even the
/// resource mapping returned by the service. A partial scan has no total.
struct SentryTileTrend: Equatable {
    enum Outcome: Equatable {
        case counts(current: Int, previous: Int, delta: Int)
        case partial, empty, offline, forbidden, unavailable
        case rateLimited(seconds: Int)
    }

    let start, end, fetched: Date
    let outcome: Outcome

    init?(_ data: ComponentJSON, resource: String) {
        let parts = resource.components(separatedBy: "/")
        func timestamp(_ key: String) -> Date? {
            guard let text = data[key]?.stringValue, let time = try? Date(text,strategy:.iso8601),
                  text == time.ISO8601Format() else { return nil }
            return time
        }
        guard [3,5,9].contains(parts.count), data["source"] == .string("sentry"),
              data["resource"] == .string(resource), data["organization"] == .string(parts[0]),
              data["project"] == .string(parts[1]), data["environment"] == .string(parts[2]),
              data["days"] == .number(7), let start = timestamp("start"), let end = timestamp("end"),
              end.timeIntervalSince(start) == 7 * 86400, let fetched = timestamp("fetched"), fetched >= end,
              let status = data["status"]?.stringValue, let rows = data["items"]?.arrayValue,
              data.objectValue?.count == (status == "rateLimited" ? 12 : 11),
              status == "ok" || rows.isEmpty else { return nil }
        switch status {
        case "ok":
            // Each scan fetches at most four pages of fifty issues.
            guard rows.count == 1, let row = rows.first, row.objectValue?.count == 3,
                  let current = row["current"]?.intValue, (0...200).contains(current),
                  let previous = row["previous"]?.intValue, (0...200).contains(previous),
                  let delta = row["delta"]?.intValue, delta == current - previous else { return nil }
            outcome = .counts(current:current,previous:previous,delta:delta)
        case "partial": outcome = .partial
        case "empty": outcome = .empty
        case "offline": outcome = .offline
        case "forbidden": outcome = .forbidden
        case "unavailable": outcome = .unavailable
        case "rateLimited":
            guard let seconds = data["retryAfter"]?.intValue, (1...86400).contains(seconds) else { return nil }
            outcome = .rateLimited(seconds:seconds)
        default: return nil
        }
        self.start = start
        self.end = end
        self.fetched = fetched
    }

    static func validate(_ page: ComponentPage) throws {
        let config = page.content["configuration"]
        let resource = config?["properties"]?["resource"]
        guard page.content["presentationVersion"] == .number(4), page.content.text("target") == "sentry",
              page.editor == nil, page.content["refresh"] == nil, page.content["state"] == nil,
              page.content["actions"] == nil, config?["required"] == .array([.string("resource")]),
              config?["type"] == .string("object"), config?["additionalProperties"] == .bool(false),
              config?["properties"]?.objectValue?.count == 1, resource?["default"] == nil,
              resource?["type"] == .string("string"), resource?["format"] == .string("resource"),
              resource?["minLength"] == .number(5), resource?["maxLength"] == .number(512),
              page.sources.count == 1, let source = page.sources.first,
              source.fieldID == "trend", source.text("operation") == "trend",
              source["input"] == .object(["resource":.string("$state.resource"),"days":.string("7")])
        else { throw ComponentPage.Invalid.unsupported }
    }
}
