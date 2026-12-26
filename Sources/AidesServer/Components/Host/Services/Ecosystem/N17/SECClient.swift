import AidesCore
import Foundation

/// The public directory is filtered on the host. EDGAR sees only the approved
/// client identity, normalized issuer ID and a bounded set of standard tags.
struct SECClient: Sendable {
    let operation: String
    let input: [String:String]
    let get: @Sendable ([String],Int) async throws -> Data
    private var key: String {
        switch operation {
        case "search": "companies"
        case "latest": "items"
        case "filings": "filings"
        default: "facts"
        }
    }

    func run() async throws -> CJ {
        do { return try await load() }
        catch let error as EDGAR.Failure {
            let status: String
            switch error {
            case .unidentified: status = "contactRequired"
            case .missing: status = "empty"
            case .invalid: status = "invalid"
            case .denied: status = "restricted"
            case .rateLimited: status = "rateLimited"
            case .limit: status = "tooLarge"
            case .unavailable: status = "unavailable"
            }
            return result([],status:status)
        }
    }

    private func result(_ values: [[String:String]], status: String, next: Int? = nil,
                        name: String? = nil, id: String? = nil) -> CJ {
        let timestamp = Date.now.ISO8601Format()
        var fields: [String:CJ] = ["status":.string(status),"retrieved":.string(timestamp),
                                   "source":.string("SEC EDGAR"),"next":.string(next.map(String.init) ?? "")]
        if let name { fields["name"] = .string(name) }
        if let id { fields["cik"] = .string(id) }
        fields[key] = .array(values.map { row in
            var actual = row
            if key == "facts" { actual["retrieved"] = timestamp }
            return .object(actual.mapValues(CJ.string))
        })
        return .object(fields)
    }

    private func text(_ field: String) -> String {
        input[field]?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
    }

    private func search(offset: Int) async throws -> CJ {
        let query = text("query")
        guard !query.isEmpty, query.utf8.count <= 128, !query.contains(where:\.isNewline) else {
            throw EDGAR.Failure.invalid
        }
        let number = try? EDGAR.cik(query)
        let entries = try EDGAR.issuers(await get(["files","company_tickers.json"],4 << 20))
        let matches = entries.filter {
            if let number { return $0.cik == number }
            return $0.ticker.uppercased() == query.uppercased() || $0.name.localizedCaseInsensitiveContains(query)
        }.sorted {
            let a = $0.ticker.uppercased() == query.uppercased(), b = $1.ticker.uppercased() == query.uppercased()
            if a != b { return a }
            return ($0.name,$0.cik,$0.ticker) < ($1.name,$1.cik,$1.ticker)
        }
        let values = matches.dropFirst(offset).prefix(12).map { ["name":$0.name,"ticker":$0.ticker,"cik":$0.cik] }
        let more = matches.count > offset + values.count
        return result(values, status:values.isEmpty ? "empty" : more ? "partial" : "ok",
                      next:more ? offset + values.count : nil)
    }

    private func load() async throws -> CJ {
        guard let offset = Int(text("offset").isEmpty ? "0" : text("offset")), (0...25000).contains(offset)
        else { throw EDGAR.Failure.invalid }
        if operation == "search" { return try await search(offset:offset) }
        guard ["latest","filings","compare","review"].contains(operation) else { throw EDGAR.Failure.invalid }
        let id = try EDGAR.cik(text("cik"))
        let year = Int(text("year"))
        let form = text("form"), start = text("from"), stop = text("through")
        if !start.isEmpty { _ = try EDGAR.date(start) }
        if !stop.isEmpty { _ = try EDGAR.date(stop) }
        guard stop.isEmpty || start <= stop,
              text("year").isEmpty || (1900...2199).contains(year ?? 0),
              form.isEmpty || form == "all" || EDGAR.reports.contains(form),
              ["","latest","original"].contains(text("basis")) else { throw EDGAR.Failure.invalid }
        let metrics: [EDGARMetric]
        if operation == "filings" { metrics = year == nil ? [] : [.assets,.income] }
        else if operation == "latest" { metrics = [] }
        else if let metric = EDGARMetric(rawValue:text("metric")) { metrics = [metric] }
        else if operation == "compare", ["","all"].contains(text("metric")) { metrics = [.revenue,.income,.research] }
        else { throw EDGAR.Failure.invalid }

        let catalog = try EDGAR.catalog(await get(["submissions","CIK\(id).json"],2 << 20), id:id)
        var filings = catalog.rows
        var incomplete = false
        if ["filings","compare"].contains(operation) {
            // Limit history work to two explicit same-issuer files. Never follow
            // a service-supplied URL or fabricate an archived period.
            let oldest = year.map { String($0 - (operation == "compare" ? 5 : 1)) } ?? start
            let archives = catalog.archives
            var loaded = 0
            for file in archives.prefix(2) {
                let enough = operation == "compare"
                    ? filings.filter({ EDGAR.annual.contains($0.form) }).count >= 5
                    : filings.filter({ (form == "all" || form.isEmpty || $0.form == form) &&
                        (stop.isEmpty || $0.filed <= stop) && $0.filed >= start }).count > offset + 12
                if oldest.isEmpty ? enough : (filings.last?.filed ?? "9999") < oldest { break }
                let history: [EDGAR.Filing]
                do { history = try EDGAR.archive(await get(["submissions",file],2 << 20), id:id) }
                catch EDGAR.Failure.missing { break }
                var used = Dictionary(uniqueKeysWithValues:filings.map { ($0.accession,$0) })
                for row in history {
                    guard let previous = used[row.accession] else {
                        used[row.accession] = row
                        continue
                    }
                    guard previous == row else { throw EDGAR.Failure.invalid }
                }
                filings = used.values.sorted { ($0.filed,$0.accession) > ($1.filed,$1.accession) }
                loaded += 1
            }
            incomplete = loaded < archives.count
        }
        var all = [EDGAR.Fact]()
        for metric in metrics {
            do {
                let path = ["api","xbrl","companyconcept","CIK" + id,"us-gaap",metric.tag + ".json"]
                all += try EDGAR.facts(await get(path,2 << 20), id:id, metric:metric)
            } catch EDGAR.Failure.missing { continue }
        }
        let name = catalog.name
        if key == "filings" || operation == "latest" {
            let selected = filings.filter { filing in
                (form.isEmpty || form == "all" || filing.form == form) && filing.filed >= start &&
                (stop.isEmpty || filing.filed <= stop) &&
                (year == nil || EDGAR.fiscalYear(filing, facts:all) == year)
            }
            let values = selected.dropFirst(offset).prefix(operation == "latest" ? 1 : 12).map {
                ["cik":id,"name":name,"form":$0.form,"filed":$0.filed,"period":$0.period,
                 "accession":$0.accession,"url":$0.url,"year":year.map(String.init) ?? ""]
            }
            let more = operation != "latest" && selected.count > offset + values.count
            let limited = incomplete || more || year != nil
            return result(values,status:limited ? "partial" : values.isEmpty ? "empty" : "ok",
                          next:more ? offset + values.count : nil,name:name,id:id)
        }

        if operation == "review" {
            let selected = all.filter { year == nil || $0.data.fy == year }
            let values = selected.dropFirst(offset).prefix(12).map {
                row(.init(metric:$0.metric, year:nil, period:$0.data.end, fact:$0, status:"reported"),
                    id:id,name:name,basis:"reported")
            }
            let more = selected.count > offset + values.count
            return result(values,status:more ? "partial" : values.isEmpty ? "empty" : "ok",
                          next:more ? offset + values.count : nil,name:name,id:id)
        }
        let original = text("basis") == "original"
        let cells = EDGAR.compare(filings, facts:all, metrics:metrics, through:year, original:original)
        let values = cells.map { row($0, id:id, name:name, basis:original ? "original" : "latest") }
        let partial = cells.contains { $0.fact == nil } || cells.count < 5 * metrics.count
        return result(values,status:values.isEmpty && !incomplete ? "empty" : partial ? "partial" : "ok",name:name,id:id)
    }

    private func row(_ cell: EDGAR.Cell, id: String, name: String, basis: String) -> [String:String] {
        var fields = ["cik":id,"name":name,"year":cell.year.map(String.init) ?? "","end":cell.period,
                      "metric":cell.metric.rawValue,"basis":basis,"status":cell.status,
                      "taxonomy":"us-gaap","tag":cell.metric.tag,"unit":""]
        if let fact = cell.fact {
            let data = fact.data
            fields["kind"] = fact.kind
            fields["start"] = data.start ?? ""
            fields["unit"] = fact.unit
            fields["value"] = fact.value
            fields["fy"] = data.fy.map(String.init) ?? ""
            fields["fp"] = data.fp ?? ""
            fields["form"] = data.form
            fields["filed"] = data.filed
            fields["accession"] = data.accn
            fields["url"] = fact.url
        }
        return fields
    }
}
