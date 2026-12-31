import AidesCore
import Foundation

struct Lookup: Codable, Sendable {
    enum Operation: String, Codable, Sendable {
        case search_skills, load_skill, list_resources, search_resources, read_resource
        case query_records, search_history, read_history, search_memory, read_operation
        case search_components, search_operations, describe_operation, invoke_operation
        case search_workspace, read_workspace

        var workspace: Bool { self == .search_workspace || self == .read_workspace }
    }
    let op: Operation
    let handle: String?
    let query: String?
    let filter: RecordFilter?
    var input: CJ?
    var offset: Int?
    // A host projection only. Never passed to the component as an input.
    var column: String?
    // Search eligible pairs only. This flag is never forwarded to a connector.
    var pairs: Bool?

    func key(for target: SourceLocation?) throws -> String {
        let key = try VerifiedEvidence.Read.key(self, target: target)
        if op == .search_workspace || op == .search_history, let query {
            // Cursor ownership is byte-exact. Normalizing two user literals
            // into one fingerprint could suppress a corrected search.
            return try TaskBasis.fingerprint([key, LocalImport.digest(Data(query.utf8)), pairs == true ? "pairs" : "hits"])
        }
        if op == .read_history, offset == 0 { return try TaskBasis.fingerprint([key, "from-start"]) }
        guard let column else { return key }
        return try TaskBasis.fingerprint([key, column])
    }

    static let rules = """
    \(ChatContextPreparation.authority)
    Never forward private data to tools. If needed, use listed operations for \(LookupLimits.batchSize.lowerBound) to \(LookupLimits.batchSize.upperBound) reads or one proposal for approval.
    """

    static func parse(_ output: String) throws -> [Lookup] {
        let data = Data(output.utf8)
        let invalid = StorageError("Invalid lookup response")
        // Reject ambiguous members (including escaped aliases) before a
        // dictionary or a typed decoder could select one of the values.
        guard data.count <= 4096,
              let object = try ComponentJSONDocument.decode(data, path: "lookup").objectValue,
              object.count == 1 else { throw invalid }
        if object["action"] == .string("answer") { return [] }
        guard let reads = object["requests"]?.arrayValue, LookupLimits.batchSize.contains(reads.count),
              let items = try JSONDecoder().decode([String:[Self]].self, from: data)["requests"],
              items.count == reads.count else { throw invalid }
        return try zip(items, reads).map { item, raw in
            guard let read = raw.objectValue else { throw invalid }
            let keys: Set<String>
            switch item.op {
            case .search_workspace:
                guard let query = item.query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !query.contains("/"), !query.contains("\\"),
                      !query.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw invalid }
                var fields: Set<String> = ["op", "query"]
                if let offset = item.offset {
                    guard offset >= 0, offset.isMultiple(of: TurnReadingPages.pageSize) else { throw invalid }
                    fields.insert("offset")
                }
                if item.pairs != nil { fields.insert("pairs") }
                keys = fields
            case .read_workspace:
                guard let handle = item.handle, handle.utf8.count == 13, handle.first == "w",
                      handle.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw invalid }
                guard (0...1_048_576).contains(item.offset ?? 0) else { throw invalid }
                keys = item.offset == nil ? ["op", "handle"] : ["op", "handle", "offset"]
            case .search_history, .read_history:
                guard item.offset ?? 0 >= 0 else { throw invalid }
                var fields: Set<String> = ["op", item.op == .search_history ? "query" : "handle"]
                if item.offset != nil { fields.insert("offset") }
                keys = fields
            case .search_skills, .search_memory: keys = ["op", "query"]
            case .list_resources: keys = item.query == nil ? ["op"] : ["op", "query"]
            case .load_skill, .read_resource: keys = ["op", "handle"]
            case .search_resources: keys = ["op", "handle", "query"]
            case .search_components, .search_operations:
                guard (0...1_000_000).contains(item.offset ?? 0), item.op != .search_components || item.handle == nil else { throw invalid }
                var fields: Set<String> = ["op", "query"]
                if item.offset != nil { fields.insert("offset") }
                if item.handle != nil { fields.insert("handle") }
                keys = fields
            case .describe_operation: keys = ["op", "handle"]
            case .read_operation, .invoke_operation:
                guard item.input?.objectValue != nil else { throw invalid }
                if let column = item.column {
                    guard item.op == .read_operation, (1...64).contains(column.utf8.count) else { throw invalid }
                    keys = ["op", "handle", "input", "column"]
                } else { keys = ["op", "handle", "input"] }
            case .query_records:
                guard let filter = read["filter"]?.objectValue,
                      Set(filter.keys).isSubset(of: ["operation", "field", "equals"]),
                      let typed = item.filter, typed.field.count <= 64, (typed.equals ?? "").count <= 120 else { throw invalid }
                keys = ["op", "handle", "filter"]
            }
            guard Set(read.keys) == keys, !keys.contains("handle") || item.handle != nil,
                  !keys.contains("query") || !(item.query ?? "").isEmpty,
                  (item.query ?? "").utf8.count <= 256, (item.handle ?? "").count <= 16 else { throw invalid }
            // Inspect decoded fields, including JSON escapes, before a lookup
            // can affect an external search or become a checkpoint dependency.
            if let query = item.query { try CloudBoundary.validate(query, local: true) }
            if let filter = item.filter,
               CloudBoundary.classify(filter.equals ?? "", field: filter.field) == .credential { throw invalid }
            if let input = item.input {
                try CloudBoundary.validate(String(decoding: try JSONEncoder.sortedComponent(input), as: UTF8.self),
                                           local: true)
            }
            return item
        }
    }
}
