import AidesCore
import Foundation

enum AnalyticsNativeSource: String {
    case ga4, searchconsole
    var directory: String { self == .ga4 ? "properties" : "sites" }
    var origin: String { self == .ga4 ? "https://analyticsdata.googleapis.com" : "https://www.googleapis.com" }
    var slot: String { self == .ga4 ? "property" : "site" }
    var operations: Set<String> { self == .ga4 ? [directory, "report"] : [directory, "report", "details"] }
    var defaults: ComponentJSON {
        let common = ComponentJSON.object(["resource":.string(""), "days":.string("7"), "endDate":.string(""),
                                           "page":.string("1"), "listPage":.string("1")])
        return self == .ga4 ? common.updating("traffic", .string("organic")) : common.updating("keyword", .string(""))
    }

    func accepts(_ page: ComponentPage) -> Bool {
        guard page.content["presentationVersion"] == .number(4), page.editor == nil,
              page.content["state"] == defaults, page.content["refresh"] == nil,
              page.sources.count == 1, let pair = page.sources.first,
              pair.fieldID == "report", pair.text("operation") == "report",
              Set(page.content.items("actions").map(\.fieldID)) == operations else { return false }
        let basic: [String:ComponentJSON] = ["resource":.string("$state.resource"),
                                            "days":.string("$state.days"), "endDate":.string("$state.endDate")]
        var paired = basic
        if self == .ga4 { paired["traffic"] = .string("organic") }
        guard pair["input"] == .object(paired) else { return false }
        for name in operations {
            guard let action = page.action(name), action.text("operation") == name else { return false }
            var fields = basic
            if name == directory { fields = ["page":.string("$state.listPage")] }
            else if self == .ga4 { fields["page"] = .string("$state.page"); fields["traffic"] = .string("$state.traffic") }
            else if name == "details" { fields["page"] = .string("$state.page"); fields["keyword"] = .string("$state.keyword") }
            guard action["input"] == .object(fields),
                  fields["page"] == nil || page.resultNode(for:name)?.text("itemsKey") == "items" else { return false }
        }
        return true
    }

    func validResource(_ id: String) -> Bool {
        if self == .ga4 { return id.wholeMatch(of: #/[1-9][0-9]{0,18}/[1-9][0-9]{0,18}/#) != nil }
        guard id.utf8.count <= 512, id.rangeOfCharacter(from:.whitespacesAndNewlines) == nil,
              id.rangeOfCharacter(from:.controlCharacters) == nil else { return false }
        return id.hasPrefix("sc-domain:") || id.hasPrefix("https://") || id.hasPrefix("http://")
    }
}

/// The inputs are constructed from native controls, never from a data row or a
/// widget response. An exact keyword is legal only in the explicitly opened details.
struct AnalyticsNativeRead: Equatable {
    let source: AnalyticsNativeSource
    let name: String
    let input: ComponentJSON
    var listing: Bool { name == source.directory }

    init?(_ name: String, source: AnalyticsNativeSource, fields: ComponentJSON, allowed: Set<String>,
          resources: [String], page: Int = 1) {
        guard source.operations.contains(name), allowed.contains(name), (1...100).contains(page) else { return nil }
        self.name = name
        self.source = source
        let index = ComponentJSON.number(Double(page))
        if name == source.directory { input = .object(["page":index]); return }
        let id = fields.text("resource")
        guard source.validResource(id), resources.contains(where: { $0.utf8.elementsEqual(id.utf8) }),
              let days = Int(fields.text("days")), [7,14,28].contains(days) else { return nil }
        var values: [String:ComponentJSON] = ["resource":.string(id), "days":.number(Double(days))]
        let end = fields.text("endDate")
        if !end.isEmpty {
            guard CivilDate.parse(end) != nil else { return nil }
            values["endDate"] = .string(end)
        }
        if source == .ga4 {
            guard ["organic","all"].contains(fields.text("traffic")) else { return nil }
            values["traffic"] = fields["traffic"]
            values["page"] = index
        } else if name == "details" {
            values["page"] = index
            let keyword = fields.text("keyword")
            if !keyword.isEmpty {
                guard keyword.utf8.count <= 256, keyword == keyword.trimmingCharacters(in:.whitespacesAndNewlines),
                      keyword.rangeOfCharacter(from:.controlCharacters) == nil else { return nil }
                values["keyword"] = .string(keyword)
            }
        } else if page != 1 || !fields.text("keyword").isEmpty { return nil }
        input = .object(values)
    }
}

struct AnalyticsNativeReceipt {
    let request: AnalyticsNativeRead
    let value: ComponentJSON
    var rows: [ComponentJSON] { value.items("items") }
    var page: Int? { value["page"]?.intValue }
    var next: Int? { value["next"]?.intValue }
    var status: String { value.text("status") }
    var hasPeriods: Bool { !request.listing && ["ok","partial","empty"].contains(status) }

    init?(_ value: ComponentJSON, request: AnalyticsNativeRead) {
        self.value = value
        self.request = request
        let source = request.source, input = request.input
        guard value.text("source") == source.rawValue, ISO8601DateFormatter().date(from:value.text("fetched")) != nil,
              value["items"]?.arrayValue != nil else { return nil }
        if ["offline","unavailable","rateLimited"].contains(status) {
            guard rows.isEmpty, value["page"] == nil, value["next"] == nil,
                  value["resource"] == nil, value["current"] == nil, value["previous"] == nil else { return nil }
            return
        }
        guard ["ok","partial","empty"].contains(status), status != "empty" || rows.isEmpty,
              value["page"] == input["page"] else { return nil }
        if value["next"] != nil {
            guard let page, page < 100, next == page + 1, !rows.isEmpty else { return nil }
        }
        if request.listing {
            guard rows.count <= (source == .ga4 ? 50 : 20), rows.allSatisfy({ row in
                let id = row.text("resource")
                return source.validResource(id) && (source == .ga4
                    ? id == row.text("account") + "/" + row.text("property") : row.text("site").utf8.elementsEqual(id.utf8))
            }) else { return nil }
            return
        }
        guard value.text("resource").utf8.elementsEqual(input.text("resource").utf8),
              value["partial"] == .bool(status == "partial"), Self.validPeriod(value, input:input),
              Self.validChange(value),
              value.text("keyword").utf8.elementsEqual(input.text("keyword").utf8),
              input["keyword"] != nil || value["keyword"] == nil,
              status != "ok" || (value["current"]?.intValue != nil && value["previous"]?.intValue != nil),
              status != "empty" || (value["current"] == nil && value["previous"] == nil) else { return nil }
        if source == .ga4 {
            guard value.text("unit") == "sessions", value["traffic"] == input["traffic"],
                  TimeZone(identifier:value.text("timeZone")) != nil, rows.count <= 50,
                  input.text("traffic") != "organic" || rows.allSatisfy({ $0.text("sourceMedium") == "google / organic" })
            else { return nil }
        } else {
            guard value.text("unit") == "clicks", value.text("timeZone") == "America/Los_Angeles",
                  value.text("dataState") == "final", value.text("site").utf8.elementsEqual(input.text("resource").utf8),
                  request.name == "report" ? rows.isEmpty : (value.flag("topRowsOnly") && rows.count <= 10),
                  input["keyword"] == nil || rows.allSatisfy({ $0.text("keyword").utf8.elementsEqual(input.text("keyword").utf8) })
            else { return nil }
        }
        guard rows.allSatisfy({ row in
            let day = row.text("date")
            return CivilDate.parse(day) != nil && day >= value.text("previousStart") && day <= value.text("currentEnd")
        }) else { return nil }
    }

    private static func validChange(_ value: ComponentJSON) -> Bool {
        for key in ["previous","current"] where value[key] != nil {
            guard let count = value[key]?.intValue, (0...9_007_199_254_740_991).contains(count) else { return false }
        }
        guard value.text("status") == "ok", let a = value["previous"]?.intValue,
              let b = value["current"]?.intValue else { return value["delta"] == nil && value["changePercent"] == nil }
        guard value["delta"]?.intValue == b-a else { return false }
        if a == 0 { return value["changePercent"] == nil }
        guard case let .number(rate) = value["changePercent"] else { return false }
        let expected = Double(b-a) * 100 / Double(a)
        return abs(rate - expected) <= max(1, abs(expected)) * 1e-10
    }

    private static func validPeriod(_ value: ComponentJSON, input: ComponentJSON) -> Bool {
        guard let days = input["days"]?.intValue, let end = CivilDate.parse(value.text("currentEnd")),
              input["endDate"] == nil || input["endDate"] == value["currentEnd"] else { return false }
        if input["endDate"] == nil {
            guard let zone = TimeZone(identifier:value.text("timeZone")),
                  let fetched = ISO8601DateFormatter().date(from:value.text("fetched")) else { return false }
            var calendar = Calendar(identifier:.gregorian)
            calendar.timeZone = zone
            let offset = value.text("source") == "ga4" ? -1 : -3
            guard let last = calendar.date(byAdding:.day,value:offset,to:fetched),
                  calendar.dateComponents([.year,.month,.day],from:last) ==
                    CivilDate.calendar.dateComponents([.year,.month,.day],from:end) else { return false }
        }
        for (key,offset) in [("currentStart",days-1),("previousEnd",days),("previousStart",days*2-1)] {
            guard let date = CivilDate.calendar.date(byAdding:.day,value:-offset,to:end),
                  CivilDate.key(date) == value.text(key) else { return false }
        }
        return true
    }
}

extension AnalyticsNativeReceipt {
    /// GA4 detail pages and the two complete provider totals are different
    /// data. Only use verified top-level totals; never count rows locally.
    var widgetTotals: ComponentJSON? {
        guard request.name == "report", hasPeriods, request.input["endDate"] == nil,
              value["host"] == nil, value["keyword"] == nil, value["topRowsOnly"] == nil else { return nil }
        var keys: Set<String> = ["source", "resource", "unit", "timeZone", "fetched", "status", "partial",
                                 "previousStart", "previousEnd", "currentStart", "currentEnd", "previous", "current"]
        switch request.source {
        case .ga4:
            guard page == 1, request.input["traffic"] == .string("organic"),
                  value["site"] == nil, value["dataState"] == nil else { return nil }
            keys.formUnion(["traffic", "sampled", "thresholded", "otherRow"])
        case .searchconsole:
            guard page == nil, rows.isEmpty, value["traffic"] == nil else { return nil }
            keys.formUnion(["site", "dataState"])
        }
        var fields = (value.objectValue ?? [:]).filter { keys.contains($0.key) }
        fields["items"] = .array([])
        return .object(fields)
    }
}
