import AidesCore
import Foundation

/// Only the host's aggregate for the implicit 30-day sandbox query is
/// eligible for this card. Never render arbitrary rows or provider messages.
struct StripeTileReport: Equatable {
    struct Balance: Identifiable, Equatable {
        let id: String
        let count, remaining: Int
    }

    let from, to: String
    let fetched: Date
    let partial: Bool
    let balances: [Balance]

    init?(_ data: ComponentJSON) {
        guard data.text("source") == "stripe", data.text("environment") == "sandbox",
              data.text("unit") == "minor", data.objectValue?.count == 8,
              let fetched = try? Date(data.text("fetched"),strategy:.iso8601),
              fetched.ISO8601Format() == data.text("fetched"),
              let rows = data["items"]?.arrayValue, rows.count <= 200 else { return nil }
        // Use the host's clock. Navigation may cross midnight or a DST change.
        let day = Date.ISO8601FormatStyle().year().month().day()
        let from = fetched.addingTimeInterval(-29 * 86400).ISO8601Format(day)
        let to = fetched.ISO8601Format(day)
        let partial = data.text("status") == "partial"
        guard data.text("from") == from, data.text("to") == to,
              partial || data.text("status") == (rows.isEmpty ? "empty" : "ok") else { return nil }
        var seen = Set<String>(), balances = [Balance]()
        var budget = 400
        for row in rows {
            let currency = row.text("currency")
            guard row.objectValue?.count == 4, currency.wholeMatch(of:/[A-Z]{3}/) != nil,
                  seen.insert(currency).inserted, let count = row["count"]?.intValue,
                  count > 0, count <= budget, let part = row["partialCount"]?.intValue,
                  (0...count).contains(part), let remaining = row["remaining"]?.intValue,
                  (count...9_007_199_254_740_991).contains(remaining) else { return nil }
            budget -= count
            balances.append(.init(id:currency,count:count,remaining:remaining))
        }
        self.from = from
        self.to = to
        self.fetched = fetched
        self.partial = partial
        self.balances = balances
    }

    static func validate(_ page: ComponentPage) throws {
        guard page.content["presentationVersion"]?.intValue == 4, page.content.text("target") == "stripe",
              page.editor == nil, page.content["refresh"] == nil, page.content["state"] == nil,
              page.content.items("actions").isEmpty, page.sources.count == 1,
              let source = page.sources.first, source.fieldID == "overdue", source.text("operation") == "overdue",
              source["input"] == .object(["resource":.string("$state.resource")])
        else { throw ComponentPage.Invalid.unsupported }
    }
}
