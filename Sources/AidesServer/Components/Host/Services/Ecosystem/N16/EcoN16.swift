import AidesCore
import Foundation

enum EcoN16: ServiceAdapter {
    private static func route(_ operation: String, _ inputs: Set<String>,
                              _ callers: Set<String> = ["view", "agent"]) -> ServiceRoute {
        var uses: Set<DataPurpose> = [.display]
        if callers.contains("agent") { uses.formUnion([.localModel, .cloudModel]) }
        if operation == "compare" { uses.insert(.storage) }
        return ServiceRoute(profile: "worldbank", operation: operation, action: "read",
                            origin: "https://api.worldbank.org", endpoint: .publicAPI("https://api.worldbank.org/v2"),
                            methods: [], scopes: [], callers: callers, inputs: inputs,
                            requiresResource: false, uses: uses)
    }

    static let routes = [
        route("catalog", ["term", "pinned"]),
        route("economies", ["term", "pinned"]),
        route("compare", ["economies", "indicators", "start", "end", "source", "includeAggregates"]),
        route("trend", ["economies", "indicators", "start", "end", "source", "includeAggregates"], ["agent"]),
        route("favorite", ["economy", "indicator"], ["widget"])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        guard session.route.profile == "worldbank", session.request.selector == nil,
              session.request.settings["connection"] == nil, session.route.callers.contains(session.request.caller)
        else { throw ComponentAdapterError.denied }
        let api = WorldBankAPI { path, query in
            try await WorldBankPacing.shared.acquire()
            let response = try await session.send(.get, path: path, query: query, limit: 512 << 10)
            if [429, 503].contains(response.status) {
                await WorldBankPacing.shared.deferReads(seconds: response.retryAfter ?? 60)
            }
            return response
        }
        return try await api.execute(session.route.operation, session.request.input)
    }
}

/// The public API has no account to key throttling to. Bound concurrency across
/// all bindings instead. Do not silently retry failed or interrupted snapshots.
private actor WorldBankPacing {
    static let shared = WorldBankPacing()
    private var next = ContinuousClock.now
    func acquire() async throws {
        let now = ContinuousClock.now
        guard next <= now + .seconds(2) else { throw ComponentAdapterError.limit }
        let slot = max(next, now)
        next = slot + .milliseconds(250)
        try await Task.sleep(until: slot, clock: .continuous)
        guard next <= ContinuousClock.now + .seconds(3) else { throw ComponentAdapterError.limit }
    }

    func deferReads(seconds: Int) {
        next = max(next, ContinuousClock.now + .seconds(min(86_400, max(5, seconds))))
    }
}

struct WorldBankAPI: Sendable {
    let get: @Sendable ([String], [URLQueryItem]) async throws -> ServiceResponse

    func execute(_ operation: String, _ input: CJ) async throws -> CJ {
        let year = Calendar(identifier: .gregorian).component(.year, from: .now)
        switch operation {
        case "catalog":
            return try choices(input, WDIIndicator.allCases.map {
                ($0.rawValue, "\($0.rawValue) · \($0.title) · \($0.explanation) · WDI 2")
            })
        case "economies":
            let countries = try await directory()
            return try choices(input, countries.map { ($0.code, $0.label) }, compact: true)
        case "compare", "trend":
            let selection = try WDISelection(input, currentYear: year)
            if operation == "trend" {
                // The native Chat card uses one categorical axis and one
                // numeric field. Keep dates as labels and units homogeneous.
                guard selection.economies.count == 1, selection.indicators.count == 1,
                      selection.years.count <= 40 else { throw ComponentAdapterError.invalid }
            }
            let series = try await load(selection)
            let comparison = try WDISeries.comparison(series, selection: selection, retrieved: .now)
            if operation == "compare" { return comparison }
            guard var trend = comparison.objectValue, let single = series.first else {
                throw ComponentAdapterError.failed
            }
            trend["items"] = .array(selection.years.map { year in
                var point: [String: CJ] = ["period": .string("\(year) · \(single.economy.code)"),
                                           "unit": .string(single.indicator.unit)]
                if let value = single.values[year] { point["value"] = .number(value) }
                return .object(point)
            })
            return .object(trend)
        case "favorite":
            guard let code = input["economy"]?.stringValue, let measure = input["indicator"]?.stringValue
            else { throw ComponentAdapterError.invalid }
            if code.isEmpty || measure.isEmpty { return .object(["items": .array([])]) }
            let selection = try WDISelection(.object([
                "economies": .array([.string(code)]), "indicators": .array([.string(measure)]),
                "source": .string("2"), "start": .int(year - 19), "end": .int(year)
            ]), currentYear: year)
            let series = try await load(selection)
            guard let item = series.first else { throw ComponentAdapterError.failed }
            let last = item.values.keys.max().map { item.row($0) }
            return .object(["items": .array(last.map { [$0] } ?? []),
                            "updated": .string(item.updated), "retrieved": .string(Date.now.ISO8601Format())])
        default: throw ComponentAdapterError.denied
        }
    }

    /// Search terms and prior selections never become URL or query parameters.
    private func choices(_ input: CJ, _ choices: [(String, String)], compact: Bool = false) throws -> CJ {
        guard let term = (input["term"] ?? .string("")).stringValue, term.utf8.count <= 320,
              let pinned = (input["pinned"] ?? .array([])).arrayValue, pinned.count <= 3 else {
            throw ComponentAdapterError.invalid
        }
        let ids = Set(pinned.compactMap(\.stringValue))
        let search = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = choices.filter {
            if ids.contains($0.0) || search == "*" { return true }
            if search.isEmpty { return !compact || ["AUS", "CHN", "USA", "WLD"].contains($0.0) }
            return $0.1.localizedCaseInsensitiveContains(search)
        }
        return .object(["items": .array(matches.map { .object(["id": .string($0.0), "label": .string($0.1)]) })])
    }

    private func directory() async throws -> [WDIEconomy] {
        let entries = try await pages(["country"], pageSize: 350, maximum: 500)
        let rows = try entries.rows.map(WDIEconomy.init)
        guard !rows.isEmpty, Set(rows.map(\.code)).count == rows.count else { throw ComponentAdapterError.failed }
        return rows
    }

    private func load(_ selection: WDISelection) async throws -> [WDISeries] {
        let directory = try await directory()
        let economies = try selection.economies.map { id in
            guard let economy = directory.first(where: { $0.code == id }),
                  !economy.aggregate || selection.includeAggregates else { throw ComponentAdapterError.denied }
            return economy
        }
        var result = [WDISeries]()
        for indicator in selection.indicators {
            let metadata = try await pages(["indicator", indicator.rawValue], pageSize: 50, maximum: 1,
                                           params: [.init(name: "source", value: "2")])
            guard let item = metadata.rows.first else { throw ComponentAdapterError.unavailable }
            try indicator.validate(item)
            for economy in economies {
                result.append(try await observations(economy, indicator, selection.years))
            }
        }
        return result
    }

    private func observations(_ economy: WDIEconomy, _ indicator: WDIIndicator,
                              _ years: ClosedRange<Int>) async throws -> WDISeries {
        let path = ["country", economy.code, "indicator", indicator.rawValue]
        let params = [URLQueryItem(name: "source", value: "2"),
                      URLQueryItem(name: "date", value: "\(years.lowerBound):\(years.upperBound)")]
        let data = try await pages(path, pageSize: 50, maximum: years.count, params: params, dated: true)
        var seen = Set<Int>(), values = [Int: Double]()
        for row in data.rows {
            guard row["indicator"]?["id"] == .string(indicator.rawValue),
                  row["indicator"]?["value"] == .string(indicator.title),
                  row["countryiso3code"] == .string(economy.code),
                  row["country"]?["id"] == .string(economy.short), row["unit"] == .string(""),
                  let date = row["date"]?.stringValue, let year = Int(date), date == String(year),
                  years.contains(year), seen.insert(year).inserted else { throw ComponentAdapterError.failed }
            if row["value"] == .null { continue }
            guard case let .number(value) = row["value"], value.isFinite, abs(value) <= 1e20,
                  row["obs_status"] == .string("") else { throw ComponentAdapterError.failed }
            values[year] = value
        }
        return WDISeries(economy: economy, indicator: indicator, updated: data.updated, values: values)
    }

    /// Metadata pages use a string for per_page, observations an integer.
    /// A partial page, revised page or HTTP 200 error envelope is never a zero.
    private func pages(_ path: [String], pageSize: Int, maximum: Int, params: [URLQueryItem] = [],
                       dated: Bool = false) async throws -> (rows: [CJ], updated: String) {
        var rows = [CJ](), total = 0, count = 0, size = 0, updated = ""
        for index in 1...8 {
            try Task.checkCancellation()
            let query = [URLQueryItem(name: "format", value: "json"),
                         URLQueryItem(name: "per_page", value: String(pageSize)),
                         URLQueryItem(name: "page", value: String(index))] + params
            let response = try await get(path, query)
            switch response.status {
            case 200: break
            case 401, 403: throw ComponentAdapterError.denied
            case 429, 503: throw ComponentAdapterError.limit
            default: throw ComponentAdapterError.unavailable
            }
            guard response.body.count <= 512 << 10 else { throw ComponentAdapterError.limit }
            // ComponentJSONDocument checks duplicate keys and only accepts
            // objects. Preserve the full provider array under one fixed key.
            let envelope = Data(#"{"page":"#.utf8) + response.body + Data("}".utf8)
            guard let document = try? ComponentJSONDocument.decode(envelope, path: "WDI", maxDepth: 12),
                  document.objectValue?.count == 1, let parts = document["page"]?.arrayValue,
                  parts.count == 2, parts[0]["page"]?.intValue == index,
                  let pages = parts[0]["pages"]?.intValue, let reported = parts[0]["total"]?.intValue,
                  let per = parts[0]["per_page"]?.intValue ?? parts[0]["per_page"]?.stringValue.flatMap(Int.init),
                  (1...pageSize).contains(per), (0...maximum).contains(reported),
                  pages == (reported + per - 1) / per || (reported == 0 && pages == 1),
                  let batch = parts[1].arrayValue ?? (parts[1] == .null && reported == 0 ? [] : nil),
                  batch.count == min(per, reported - rows.count) else { throw ComponentAdapterError.failed }
            if index == 1 { total = reported; count = pages; size = per }
            guard reported == total, pages == count, size == per else { throw ComponentAdapterError.conflict }
            if dated {
                guard parts[0]["sourceid"] == .string("2"), let stamp = parts[0]["lastupdated"]?.stringValue,
                      stamp.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
                      (try? Date(stamp + "T00:00:00Z", strategy: .iso8601)) != nil,
                      index == 1 || stamp == updated else { throw ComponentAdapterError.conflict }
                updated = stamp
            }
            rows += batch
            if index >= count { return (rows, updated) }
        }
        throw ComponentAdapterError.limit
    }
}
