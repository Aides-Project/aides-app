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
        // Keep the same source, mapping, window and scan validation as the View.
        let query = SentryNativeQuery(resource:resource)
        guard let sample = SentryNativeResult(data,operation:"trend",query:query) else { return nil }
        switch sample.status {
        case "ok":
            guard let row = sample.rows.first, let current = row["current"]?.intValue,
                  let previous = row["previous"]?.intValue, let delta = row["delta"]?.intValue else { return nil }
            outcome = .counts(current:current,previous:previous,delta:delta)
        case "partial": outcome = .partial
        case "empty": outcome = .empty
        case "offline": outcome = .offline
        case "forbidden": outcome = .forbidden
        case "unavailable": outcome = .unavailable
        case "rateLimited":
            guard let seconds = sample.retryAfter else { return nil }
            outcome = .rateLimited(seconds:seconds)
        default: return nil
        }
        start = sample.start
        end = sample.end
        fetched = sample.fetched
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
