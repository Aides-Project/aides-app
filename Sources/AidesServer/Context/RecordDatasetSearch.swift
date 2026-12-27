import AidesCore
import Foundation

/// Personal workspace records belong to the dataset's Area, even after
/// uninstall. A connector may constrain onward use, never transfer ownership.
struct RecordDatasetSearch {
    private let set: ComponentDataset
    private let workspace: UUID
    private let binding: ComponentBinding?
    private let collections: [CJ]
    private let cloudCollections: Set<String>
    let stamp: String

    static let stale = StorageError("The record, its owner or its permissions changed. Search again.")

    init(_ id: UUID, in state: ServerState) throws {
        guard let workspace = state.workspaceID, let data = state.components.datasets[id], data.id == id,
              !LocalDatasetUse.sensitive(data, in: state),
              data.revision >= 0, data.copiesVerified != false, data.definition != ComponentDataset.documents,
              state.app.areas.filter({ $0.id == data.area }).count == 1 else { throw Self.stale }
        let descriptors = try data.definition.entries("collections", "dataset")
        let managers = (state.bindings ?? []).filter {
            $0.kind == .connector && $0.area == data.area && $0.component == data.manager?.uuidString &&
            ServerState.datasetIDs(state.components.settings[$0.id]).contains(id)
        }
        let connector = managers.count == 1 ? managers.first : nil
        var permitted: Set<String> = []
        if let connector, connector.projects.isEmpty,
           let config = state.components.settings[connector.id], config["connection"] == nil,
           let definition = state.installed?[connector.component]?.definition(connector) {
            let hostLookup: Bool
            if let scope = data.ordinaryRecordScope {
                hostLookup = try data.ordinaryLookupScope(connector, in: state) == scope
            } else { hostLookup = false }
            for op in definition["operations"]?.list ?? [] {
                guard connector.eligible || (hostLookup && ComponentDataset.permitsOrdinaryLookup(op)),
                      config["operations"]?.strings.contains(op["id"]?.text ?? "") == true,
                      op["effects"]?.strings == ["read"], let call = op["execution"],
                      call["adapter"] == .string("storage"), ["list","get"].contains(call["action"]?.text ?? ""),
                      let collection = call["collection"]?.stringValue,
                      let grant = try? state.storageAccess(connector, execution: call),
                      grant.dataset.id == id else { continue }
                // A fresh read-only setup can project the full collection.
                // Never expose an omitted column through the host search.
                if let projected = grant.projection {
                    guard hostLookup, let shape = descriptors.first(where: { $0["id"] == .string(collection) }),
                          let fields = shape["schema"]?["properties"]?.objectValue?.keys,
                          projected.isSuperset(of: fields) else { continue }
                }
                permitted.insert(collection)
            }
        }
        let grants = try managers.map { manager in
            try TaskBasis.fingerprint([TaskBasis.fingerprint(manager),
                TaskBasis.fingerprint(state.components.settings[manager.id]),
                TaskBasis.fingerprint(state.installed?[manager.component]?.generation)])
        }.sorted()
        let epoch = state.componentEpoch(data.manager?.uuidString ?? "", in: data.area)?.uuidString ?? ""
        let identity = [workspace.uuidString, data.area.uuidString, epoch, id.uuidString, String(data.revision),
                        data.manager?.uuidString ?? "", data.source?.uuidString ?? "", data.name]
        stamp = try TaskBasis.fingerprint(identity + [TaskBasis.fingerprint(data.created),
            TaskBasis.fingerprint(data.definition), TaskBasis.fingerprint(grants), TaskBasis.fingerprint(permitted.sorted())])
        self.workspace = workspace
        binding = connector
        set = data
        collections = descriptors
        cloudCollections = permitted
    }

    struct Match {
        let candidate: WorkspaceCandidate
        let body: String
        var event: CJ?
    }

    private struct Projection {
        let index: Int
        let collection: String
        let fields: Set<String>
        let columns: [String]
        let dates: [String]
        let amount: Bool
        let level: CloudBoundary.Level
    }

    private func projection(_ index: Int) throws -> Projection {
        guard collections.indices.contains(index) else { throw Self.stale }
        let shape = collections[index]
        let collection = try shape.field("id")
        guard let fields = shape["schema"]?["properties"]?.objectValue else { throw Self.stale }
        // No reference traversal, resource locations, opaque objects or undeclared keys.
        let columns = fields.compactMap { key, spec -> String? in
            let normalized = key.lowercased().filter(\.isLetter)
            guard !["id","version","source","document","directory","path","accountid","deviceid","headers",
                    "lastoperation","owner","location","private","localonly","eligible","outbound"].contains(normalized),
                  shape["references"]?[key] == nil,
                  ["integer","number","boolean","string"].contains(spec["type"]?.text ?? ""),
                  spec["format"] == nil || ["date","date-time","decimal"].contains(spec["format"]?.text ?? ""),
                  CloudBoundary.classify(key, field: key) != .credential else { return nil }
            return key
        }.sorted()
        guard !columns.isEmpty, columns.count <= 126 else { throw Self.stale }
        let amount = fields["amount"]
        let numeric = amount?["format"]?.text == "decimal" || ["number","integer"].contains(amount?["type"]?.text ?? "")
        let base: CloudBoundary.Level = cloudCollections.contains(collection) ? .ordinary : .localOnly
        let level = CloudBoundary.classify(set.name, inherited: base)
        guard level != .credential, Self.safe(set.name) else { throw Self.stale }
        let dates = columns.filter { fields[$0]?["format"] == .string("date") || $0 == "date" || $0 == "due" }
        return Projection(index: index, collection: collection, fields: Set(columns).union(["id", "version"]),
                          columns: columns, dates: dates, amount: numeric && columns.contains("amount"), level: level)
    }

    private static func safe(_ text: String) -> Bool {
        !text.lowercased().contains("file://") && !text.hasPrefix("/") && AgentProjection.displayable(text)
    }

    private struct Row {
        let offset: Int
        let item: CJ
        let title: String
        let body: String
        let localOnly: Bool
    }

    /// Descriptions, flashcard questions and terms can be the entire body.
    /// Keep these display fallbacks on-device, even for cloud-eligible rows.
    static func directoryTitle(_ item: CJ, fallback: String, local: Bool) -> String {
        let fields = local ? ["title", "description", "name", "question", "term"] : ["title", "name"]
        return fields.compactMap { item[$0]?.stringValue }.first { !$0.isEmpty } ?? fallback
    }

    private func page(_ p: Projection, offset: Int, count: Int, local: Bool) throws -> [Row] {
        let call = CJ.object(["action": .string("list"), "collection": .string(p.collection)])
        let input = CJ.object(["offset": .int(offset), "limit": .int(count), "revision": .int(set.revision),
                               "fields": .array(p.fields.sorted().map(CJ.string))])
        let result = try set.query(call, input: input, projection: p.fields)
        let records = set.records[p.collection] ?? []
        return (result["items"]?.list ?? []).enumerated().compactMap { i, item in
            guard let id = item["id"]?.stringValue, !id.isEmpty, records.indices.contains(offset + i),
                  CloudBoundary.classify(id) != .credential, Self.safe(id) else { return nil }
            let original = records[offset + i]
            var level = p.level
            if original["private"] == .bool(true) || original["localOnly"] == .bool(true) ||
                original["eligible"] == .bool(false) || original["outbound"] == .bool(false) {
                level = .localOnly
            }
            var lines = [String]()
            for key in p.columns {
                guard let value = item[key] else { continue }
                let text: String
                switch value {
                case .string(let string): text = string
                case .number(let number): text = NSNumber(value: number).stringValue
                case .bool(let flag): text = String(flag)
                default: return nil
                }
                guard Self.safe(text), Self.safe(key) else { return nil }
                level = CloudBoundary.classify(text, field: key, inherited: level)
                if level == .credential { return nil }
                lines.append("\(key): \(text)")
            }
            guard !lines.isEmpty else { return nil }
            let body = ([set.name] + lines).joined(separator: "\n")
            level = CloudBoundary.classify(body, inherited: level)
            guard level != .credential else { return nil }
            let title = Self.directoryTitle(item, fallback: set.name, local: local)
            return Row(offset: offset + i, item: item, title: title, body: body, localOnly: level != .ordinary)
        }
    }

    private func match(_ p: Projection, rows: [Row], total: Bool) throws -> Match {
        guard let first = rows.first else { throw Self.stale }
        let title: String, body: String, position: String
        var event: CJ?
        if total {
            guard p.amount, rows.allSatisfy({ $0.item["amount"] != nil }) else { throw Self.stale }
            // Query a value-type view of exactly the matched visible rows. No
            // hidden rows can influence totals, and no write is sent to a manager.
            var subset = set
            subset.records = [p.collection: rows.map(\.item)]
            let call = CJ.object(["action": .string("summary"), "collection": .string(p.collection), "field": .string("amount")])
            let input = CJ.object(["revision": .int(set.revision), "fields": .array([.string("amount")])])
            let result = try subset.query(call, input: input, projection: p.fields)
            guard let sum = result["sum"]?.stringValue, result["count"]?.intValue == rows.count else { throw Self.stale }
            let ranges = IndexSet(rows.map(\.offset)).rangeView.map { "\($0.lowerBound)-\($0.upperBound)" }
            position = "sum:\(p.index):" + ranges.joined(separator: ",")
            guard position.utf8.count <= 4096 else { throw Self.stale }
            title = set.name
            body = "\(title)\nVisible amount total / 可见金额合计: \(sum) (\(rows.count))"
        } else {
            guard rows.count == 1 else { throw Self.stale }
            position = "row:\(p.index):\(first.offset)"
            title = first.title
            body = first.body
            if set.definition["id"]?.text == "calendar", p.collection == "events",
               first.item["version"]?.intValue != nil,
               ["date","title","time","timeZone"].allSatisfy({ first.item[$0]?.stringValue != nil }) {
                event = .object((first.item.objectValue ?? [:]).filter {
                    ["id","version","date","title","time","timeZone"].contains($0.key)
                })
            }
        }
        let fingerprint = try TaskBasis.fingerprint([stamp, position, TaskBasis.fingerprint(rows.map(\.item))])
        let source = WorkspaceSource(workspace: workspace, area: set.area, kind: .record, id: set.id,
            version: set.revision, position: position, fingerprint: fingerprint, binding: binding?.id,
            generation: binding?.generation, localOnly: rows.contains(where: \.localOnly))
        let hit = WorkspaceCandidate(source: source, title: String(title.prefix(160)),
            excerpt: String(body.prefix(320)), score: total ? 8 : 2)
        return Match(candidate: hit, body: body, event: event)
    }

    /// Match the recorded civil day, independent of the Hub's current time
    /// zone. Keep every matching week; a weekday is not a unique event.
    private static func weekday(_ query: String) -> Int? {
        let days = [["周日", "星期日", "周天", "星期天", "sunday"], ["周一", "星期一", "monday"],
                    ["周二", "星期二", "tuesday"], ["周三", "星期三", "wednesday"],
                    ["周四", "星期四", "thursday"], ["周五", "星期五", "friday"],
                    ["周六", "星期六", "saturday"]]
        return days.firstIndex { $0.contains(query.lowercased()) }.map { $0 + 1 }
    }

    private static func matchesDay(_ day: Int?, row: Row, columns: [String]) -> Bool {
        guard let day else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return columns.contains { key in
            guard let date = row.item[key]?.stringValue, date.utf8.count == 10,
                  let anchor = try? Date(date + "T00:00:00Z", strategy: .iso8601) else { return false }
            return calendar.component(.weekday, from: anchor) == day
        }
    }

    func search(_ query: String, local: Bool) throws -> WorkspaceCandidates {
        var result = WorkspaceCandidates()
        let markers = #"(?:\b(?:sum|total)(?:\s+(?:of|for))?\b|总金额|总额|合计|总计)"#
        let term = query.replacingOccurrences(of: markers, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for index in collections.indices {
            do {
                let p = try projection(index)
                guard local || p.level == .ordinary else { continue }
                let total = query != term && p.amount
                let needle = total ? term : query
                let weekday = Self.weekday(needle)
                var selected: [Row] = []
                for start in stride(from: 0, to: set.records[p.collection]?.count ?? 0, by: 500) {
                    try Task.checkCancellation()
                    for row in try page(p, offset: start, count: 500, local: local) where local || !row.localOnly {
                        guard needle.isEmpty || row.body.localizedCaseInsensitiveContains(needle) ||
                                Self.matchesDay(weekday, row: row, columns: p.dates) else { continue }
                        if total { selected.append(row) }
                        else { result.hits.append(try match(p, rows: [row], total: false).candidate) }
                    }
                }
                if !selected.isEmpty {
                    result.hits.append(try match(p, rows: selected, total: true).candidate)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { result.issues.append(.init(kind: .record, reason: .partial, area: set.area)) }
        }
        return result
    }

    /// Recheck the host's exact, previously linked row after a calendar edit.
    /// The caller has already verified its stable row key and grant generation.
    /// This does not issue a locator or permit widening a local-only reference.
    func requireLinkedCalendarRow(_ row: CJ, at offset: Int, manager: UUID, localOnly: Bool) throws {
        guard binding?.id == manager, set.definition["id"] == .string("calendar"),
              let index = collections.firstIndex(where: { $0["id"] == .string("events") }),
              let current = try page(projection(index), offset: offset, count: 1, local: true).first,
              current.item == row, localOnly || !current.localOnly else { throw Self.stale }
    }

    func resolve(_ source: WorkspaceSource) throws -> Match {
        guard source.workspace == workspace, source.area == set.area, source.version == set.revision,
              source.position.utf8.count <= 4096 else { throw Self.stale }
        let parts = source.position.split(separator: ":")
        guard parts.count == 3, let index = Int(parts[1]) else { throw Self.stale }
        let p = try projection(index)
        let count = set.records[p.collection]?.count ?? 0
        var rows: [Row] = []
        if parts[0] == "row", let offset = Int(parts[2]), (0..<count).contains(offset) {
            rows = try page(p, offset: offset, count: 1, local: true)
        } else if parts[0] == "sum" {
            var end = 0
            for range in parts[2].split(separator: ",") {
                let bounds = range.split(separator: "-")
                guard bounds.count == 2, let start = Int(bounds[0]), let stop = Int(bounds[1]),
                      start >= end, stop > start, stop <= count else { throw Self.stale }
                for base in stride(from: start, to: stop, by: 500) {
                    try Task.checkCancellation()
                    rows += try page(p, offset: base, count: min(500, stop - base), local: true)
                }
                end = stop
            }
        }
        let found = try match(p, rows: rows, total: parts[0] == "sum")
        guard found.candidate.source == source.unsigned else { throw Self.stale }
        return found
    }
}
