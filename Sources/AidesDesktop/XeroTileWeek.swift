import AidesCore
import Foundation

/// A complete zero is a measurement. A truncated scan has no count at all.
/// Keep the original calendar interval even if the user opens it next week.
struct XeroTileWeek: Equatable {
    let from, to: String
    let fetched: Date
    let count: Int?

    init?(_ data: ComponentJSON) {
        let from = data.text("from"), to = data.text("to")
        var utc = Calendar(identifier:.iso8601)
        utc.timeZone = .gmt
        let day = Date.ISO8601FormatStyle().year().month().day()
        guard data.text("source") == "xero", let fields = data.objectValue,
              Set(fields.keys).isSubset(of:["status","source","fetched","items","count","from","to"]),
              let fetched = try? Date(data.text("fetched"),strategy:.iso8601),
              data.text("fetched") == fetched.ISO8601Format(),
              let week = utc.dateInterval(of:.weekOfYear,for:fetched),
              from == week.start.ISO8601Format(day),
              to == week.end.addingTimeInterval(-86400).ISO8601Format(day)
        else { return nil }
        switch data.text("status") {
        case "ok":
            guard let value = data["count"]?.intValue, (0...1000).contains(value),
                  data["items"] == .array([.object(["count":.number(Double(value))])]) else { return nil }
            count = value
        case "partial":
            guard data["count"] == nil, data["items"] == .array([]) else { return nil }
            count = nil
        default: return nil
        }
        self.from = from
        self.to = to
        self.fetched = fetched
    }

    static func validate(_ page: ComponentPage) throws {
        guard page.content["presentationVersion"]?.intValue == 4, page.content.text("target") == "xero",
              page.editor == nil, page.content["refresh"] == nil, page.content["state"] == nil,
              page.content.items("actions").isEmpty, page.sources.count == 1,
              let source = page.sources.first, source.fieldID == "week", source.text("operation") == "week",
              source["input"] == .object(["resource":.string("$state.resource")])
        else { throw ComponentPage.Invalid.unsupported }
    }
}
