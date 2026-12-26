import AidesCore
import Foundation

/// Keep one row per statement, including deprecated and conflicting ones.
/// Never turn a publication date into an edition or resolve a QID by name.
struct WikidataStatements {
    private static let priority = ["P50", "P577", "P31", "P629", "P747", "P106"]
    let qid: String
    let agent: Bool
    private(set) var partial = false
    private(set) var rows: [CJ] = []

    init(_ claims: CJ, qid: String, agent: Bool) throws {
        self.qid = qid
        self.agent = agent
        let groups = try Self.map(claims)
        let keys = Self.priority + (agent ? [] : groups.keys.filter { !Self.priority.contains($0) }.sorted())
        var bytes = 0
        var seen = Set<String>()
        for key in keys {
            guard let group = groups[key] else { continue }
            guard Self.property(key), let list = group.arrayValue else { throw ComponentAdapterError.invalid }
            for statement in list {
                guard rows.count < (agent ? 32 : 256) else { partial = true; return }
                let row = try project(statement, key: key)
                guard let id = row["statement"]?.stringValue, seen.insert(id.uppercased()).inserted else {
                    throw ComponentAdapterError.invalid
                }
                bytes += try JSONEncoder().encode(row).count
                guard bytes <= (agent ? 16 : 256) << 10 else { partial = true; return }
                rows.append(row)
            }
        }
    }

    // MediaWiki formatversion=1 serializes empty maps as [].
    static func map(_ value: CJ) throws -> [String:CJ] {
        if value == .array([]) { return [:] }
        guard let object = value.objectValue else { throw ComponentAdapterError.invalid }
        return object
    }

    private static func property(_ key: String) -> Bool {
        key.wholeMatch(of: /P[1-9][0-9]{0,11}/) != nil
    }

    private mutating func project(_ row: CJ, key: String) throws -> CJ {
        guard row["type"] == .string("statement"), let id = row["id"]?.stringValue,
              id.uppercased().hasPrefix(qid + "$"), id.wholeMatch(of: /[Qq][1-9][0-9]{0,11}\$[0-9a-fA-F-]{1,64}/) != nil,
              let rank = row["rank"]?.stringValue, ["normal","preferred","deprecated"].contains(rank),
              let main = row["mainsnak"], let kind = main["snaktype"]?.stringValue,
              let refs = (row["references"] ?? .array([])).arrayValue else { throw ComponentAdapterError.invalid }
        let value = try render(main, key: key, primary: true)
        let qualifiers = try group(row["qualifiers"] ?? .object([:]))
        var sources = [String]()
        for reference in refs.prefix(agent ? 8 : 32) {
            guard let snaks = reference["snaks"], let hash = reference["hash"]?.stringValue,
                  hash.wholeMatch(of: /[0-9a-fA-F]{40}/) != nil else { throw ComponentAdapterError.invalid }
            let fields = try group(snaks)
            guard !fields.isEmpty else { throw ComponentAdapterError.invalid }
            sources.append("#" + hash + " " + fields)
        }
        if refs.count > sources.count { partial = true; sources.append("…") }
        return .object(["property":.string(key), "value":.string(value), "kind":.string(kind),
                        "rank":.string(rank), "statement":.string(id), "qualifiers":.string(qualifiers),
                        "references":.string(bounded(sources.joined(separator: "\n")))])
    }

    private mutating func group(_ value: CJ) throws -> String {
        let map = try Self.map(value)
        var pairs = [String]()
        for key in map.keys.sorted() {
            guard Self.property(key), let snaks = map[key]?.arrayValue, !snaks.isEmpty else {
                throw ComponentAdapterError.invalid
            }
            for snak in snaks {
                if pairs.count >= 32 { partial = true; return bounded((pairs + ["…"]).joined(separator: " · ")) }
                let value = try render(snak, key: key, primary: false)
                pairs.append(key + "=" + value)
            }
        }
        return bounded(pairs.joined(separator: " · "))
    }

    private mutating func bounded(_ text: String) -> String {
        let limit = agent ? 1024 : 8192
        guard text.utf8.count > limit else { return text }
        partial = true
        return String(decoding: text.utf8.prefix(limit - 6), as: UTF8.self) + "…"
    }

    private mutating func render(_ snak: CJ, key: String, primary: Bool) throws -> String {
        let invalid = ComponentAdapterError.invalid
        guard snak["property"] == .string(key), let kind = snak["snaktype"]?.stringValue else { throw invalid }
        if kind == "novalue" || kind == "somevalue" {
            guard snak["datavalue"] == nil else { throw invalid }
            return kind
        }
        guard kind == "value", let data = snak["datavalue"], let value = data["value"],
              let type = data["type"]?.stringValue else { throw invalid }
        if primary, key == "P577" ? type != "time" : type != "wikibase-entityid" && Self.priority.contains(key) {
            throw invalid
        }
        switch type {
        case "wikibase-entityid":
            guard let id = value["id"]?.stringValue, id.wholeMatch(of: /[QPLME][1-9][0-9]{0,11}(-[FS][1-9][0-9]{0,11})?/) != nil,
                  !primary || !Self.priority.contains(key) || WikidataQuery.validID(id) else { throw invalid }
            return id
        case "time":
            guard let time = value["time"]?.stringValue,
                  time.wholeMatch(of: /[+-][0-9]{4,16}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/) != nil,
                  let precision = value["precision"]?.intValue, (0...14).contains(precision),
                  let calendar = value["calendarmodel"]?.stringValue,
                  let id = calendar.split(separator: "/").last.map(String.init), WikidataQuery.validID(id),
                  let before = value["before"]?.intValue, before >= 0, let after = value["after"]?.intValue, after >= 0,
                  let zone = value["timezone"]?.intValue else { throw invalid }
            return "\(time) [precision=\(precision), calendar=\(id), before=\(before), after=\(after), timezone=\(zone)]"
        case "string":
            guard let text = value.stringValue else { throw invalid }
            if agent { return "[…]" }
            return bounded(WikidataQuery.plain(text))
        case "monolingualtext", "quantity", "globecoordinate":
            if agent { return "[…]" }
            let allowed: Set<String> = switch type {
            case "monolingualtext": ["language","text"]
            case "quantity": ["amount","upperBound","lowerBound","unit"]
            default: ["latitude","longitude","altitude","precision","globe"]
            }
            guard let object = value.objectValue else { throw invalid }
            let fields = object.filter { allowed.contains($0.key) && $0.value.objectValue == nil && $0.value.arrayValue == nil }
            guard !fields.isEmpty else { throw invalid }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
            return bounded(String(decoding: try encoder.encode(fields), as: UTF8.self))
        default:
            partial = true
            return "[…]"
        }
    }
}
