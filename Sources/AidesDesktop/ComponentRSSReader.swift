import AidesCore
import Foundation

extension ComponentClient {
    func rssConnector(for binding: ComponentJSON) -> ComponentJSON? {
        guard let link = bindings.first(where:{ $0["id"] == binding["connector"] }),
              let package = installations.first(where:{ $0["id"] == binding["installation"] }),
              RSSBinding.matches(package["connectors"]?[link.text("entry")]) else { return nil }
        return link
    }
}

/// The package supplies the page, messages and operations. The host builds
/// inputs from the exact live subscription, never from untrusted feed text.
struct RSSReader {
    let connector: ComponentJSON
    let source: String
    let widget: Bool
    let allowed: Set<String>

    @MainActor init(client: ComponentClient, binding: ComponentJSON, page: ComponentPage) throws {
        let widget = binding.text("kind") == "widget"
        guard ["view","widget"].contains(binding.text("kind")), binding.flag("enabled"),
              client.bindings.contains(binding), !client.pagePresentation(binding).needsReview,
              let connector = client.rssConnector(for:binding), let source = RSSBinding.source(connector),
              let item = client.installations.first(where:{ $0["id"] == binding["installation"] }),
              let definition = item["connectors"]?[connector.text("entry")],
              page.editor == nil else { throw ComponentPage.Invalid.unsupported }

        let reads: Set<String> = widget ? ["cached","marks"] : ["cached","marks","feeds"]
        let actions: Set<String> = widget ? [] : ["timeline","article","save-feed","save-mark","delete-feed","delete-mark"]
        let commands = page.content.items("actions")
        guard Set(page.sources.map(\.fieldID)) == reads, Set(commands.map(\.fieldID)) == actions,
              page.sources.first?.fieldID == "cached" else { throw ComponentPage.Invalid.unsupported }
        var available = Set<String>()
        for entry in page.sources + commands {
            let name = entry.fieldID
            guard name == entry.text("operation"),
                  let op = definition.items("operations").first(where:{ $0.fieldID == name }),
                  op.strings("availability").contains(binding.text("kind")), let execution = op["execution"]
            else { throw ComponentPage.Invalid.unsupported }
            let effects = Set(op.strings("effects"))
            if ["cached","timeline","article"].contains(name) {
                guard execution.text("adapter") == "host", execution["version"] == .number(1),
                      execution.text("capability") == "service", execution.text("action") == "read",
                      execution["profile"]?.fieldID == "rss", effects == ["read","outbound"],
                      (name == "article") == (op["output"]?["properties"]?["contentPreview"]?["type"] == .string("object"))
                else { throw ComponentPage.Invalid.unsupported }
            } else {
                let mode = reads.contains(name) ? "list" : name.hasPrefix("save-") ? "commit" : "delete"
                let collection = name.contains("mark") ? "marks" : "feeds"
                let expected: Set<String> = mode == "list" ? ["read"] : mode == "commit" ? ["create","update"] : ["delete"]
                guard execution.text("adapter") == "storage", execution.text("slot") == "reading",
                      execution.text("collection") == collection, execution.text("action") == mode, effects == expected
                else { throw ComponentPage.Invalid.unsupported }
                guard let slot = connector["slots"]?["reading"],
                      slot.strings("permissions").contains(mode == "list" ? "read" : "manage") else { continue }
            }
            if connector.strings("operations").contains(name) { available.insert(name) }
        }
        guard available.contains("cached") else { throw ServerError.response(status:403,message:L10n.text("Permission denied.")) }
        self.connector = connector
        self.source = source
        self.widget = widget
        allowed = available
    }

    /// Only read projections here. No refresh, article preview, Agent or sync
    /// operation may be triggered by a visible page or its Widget timer.
    @MainActor func load(_ read: (String, ComponentJSON) async throws -> ComponentJSON) async throws -> RSSSnapshot {
        let cache = try await read("cached",.object(["resource":.string(source)]))
        try Task.checkCancellation()
        var snapshot = try RSSSnapshot(reader:self,cache:cache)
        let filter: ComponentJSON = .object(["source":.string(source)])
        if allowed.contains("marks") && !snapshot.rows.isEmpty {
            let ids = snapshot.rows.map { ComponentJSON.string($0.fieldID) }
            let marks = try await read("marks",.object(["filter":filter,"ids":.array(ids),"limit":.number(Double(ids.count))]))
            try Task.checkCancellation()
            try snapshot.merge(marks,collection:"marks")
        }
        if allowed.contains("feeds") {
            var input = ComponentJSON.object(["filter":filter,"limit":.number(1)])
            if let revision = snapshot.revision { input = input.updating("revision",.number(Double(revision))) }
            let feeds = try await read("feeds",input)
            try Task.checkCancellation()
            try snapshot.merge(feeds,collection:"feeds")
        }
        return snapshot
    }
}

struct RSSSnapshot {
    let reader: RSSReader
    let cache: ComponentJSON
    let rows: [ComponentJSON]
    private(set) var revision: Int?
    private(set) var feed: ComponentJSON?
    private(set) var marks: [String:ComponentJSON]?
    private(set) var groupLoaded = false

    init(reader: RSSReader, cache: ComponentJSON) throws {
        let rows = cache.items("items")
        guard cache.text("source") == reader.source, cache["items"]?.arrayValue != nil,
              ["ok","partial","empty","unavailable","rateLimited"].contains(cache.text("status")),
              cache["stale"]?.boolValue != nil, cache["contentPreview"] == nil,
              rows.count <= (reader.widget ? 5 : 64), Set(rows.map(\.fieldID)).count == rows.count,
              rows.allSatisfy({ row in
                  row.fieldID.wholeMatch(of:/[a-f0-9]{64}/) != nil &&
                      row.text("version").wholeMatch(of:/[a-f0-9]{64}/) != nil &&
                      (!reader.widget || row["summary"] == nil)
              }) else { throw ServerError.invalidResponse }
        self.cache = cache
        self.reader = reader
        self.rows = rows
    }

    mutating func merge(_ result: ComponentJSON, collection: String) throws {
        guard let items = result["items"]?.arrayValue, result["total"]?.intValue == items.count,
              result["partial"] == .bool(false), let revision = result["revision"]?.intValue, revision >= 0,
              self.revision == nil || revision == self.revision, items.allSatisfy({
                  $0.text("source") == reader.source && ($0["version"]?.intValue ?? 0) > 0
              }) else { throw ServerError.invalidResponse }
        if collection == "marks" {
            let ids = Set(rows.map(\.fieldID))
            var indexed = [String:ComponentJSON]()
            for row in items {
                guard ids.contains(row.fieldID), indexed[row.fieldID] == nil,
                      row["read"]?.boolValue != nil, row["favorite"]?.boolValue != nil
                else { throw ServerError.invalidResponse }
                indexed[row.fieldID] = row
            }
            marks = indexed
        } else {
            guard collection == "feeds", items.count <= 1, items.allSatisfy({
                UUID(uuidString:$0.fieldID) != nil && $0["group"]?.stringValue != nil && $0["retain"]?.boolValue != nil
            }) else { throw ServerError.invalidResponse }
            feed = items.first
            groupLoaded = true
        }
        self.revision = revision
    }

    var unread: Int? {
        guard !cache.text("asOf").isEmpty else { return nil }
        if cache.text("status") == "empty", rows.isEmpty { return 0 }
        guard ["ok","partial"].contains(cache.text("status")), !rows.isEmpty, let marks else { return nil }
        return rows.filter { marks[$0.fieldID]?.flag("read") != true }.count
    }

    func filtered(_ query: String, unread: Bool, favorites: Bool) -> [ComponentJSON] {
        rows.filter { row in
            let status = marks?[row.fieldID]
            return (!unread || (marks != nil && status?.flag("read") != true)) &&
                (!favorites || status?.flag("favorite") == true) &&
                (query.isEmpty || row.text("title").localizedCaseInsensitiveContains(query) ||
                    row.text("summary").localizedCaseInsensitiveContains(query))
        }
    }

    func input(_ action: String, selection: ComponentJSON) throws -> ComponentJSON {
        let invalid = ComponentPage.Invalid.missingValue
        guard reader.allowed.contains(action), !reader.widget else { throw invalid }
        let source = ComponentJSON.string(reader.source)
        if action == "timeline" { return .object(["resource":source]) }
        var record: ComponentJSON
        if action == "save-feed" || action == "delete-feed" {
            guard groupLoaded else { throw invalid }
            record = feed ?? .object(["id":.string(UUID().uuidString),"source":source])
            if action == "save-feed" {
                guard let group = selection["group"]?.stringValue, group.count <= 80,
                      ComponentContentText.safe(group,multiline:false), selection["retain"]?.boolValue != nil else { throw invalid }
                record = record.updating("group",.string(group.trimmed)).updating("retain",selection["retain"])
            }
        } else {
            guard let row = rows.first(where:{ $0.fieldID == selection.fieldID && $0["version"] == selection["version"] })
            else { throw invalid }
            if action == "article" {
                return .object(["resource":source,"id":.string(row.fieldID),"version":.string(row.text("version"))])
            }
            guard let marks, ["save-mark","delete-mark"].contains(action) else { throw invalid }
            record = marks[row.fieldID] ?? .object(["id":.string(row.fieldID),"source":source,"read":.bool(false),"favorite":.bool(false)])
            if action == "save-mark" {
                let key = selection.text("toggle")
                guard ["read","favorite"].contains(key) else { throw invalid }
                record = record.updating(key,.bool(!record.flag(key)))
            }
        }
        guard let revision else { throw invalid }
        let stamp = ComponentJSON.number(Double(revision))
        if action.hasPrefix("delete-") {
            guard let version = record["version"] else { throw invalid }
            return .object(["id":.string(record.fieldID),"version":version,"revision":stamp])
        }
        return .object(["revision":stamp,"records":.array([record])])
    }
}
