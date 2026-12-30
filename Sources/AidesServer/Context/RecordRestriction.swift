import AidesCore
import Foundation

/// The table boundary is the frozen operation grant. A Skill, a model
/// proposal and a message can never add a binding to this set.
struct ReadConditions: Sendable {
    let selected: Set<UUID>
    let readOnly: Bool
    private let basis: TaskBasis?

    init(_ request: ContextRequest) {
        selected = Set(request.selection?.approved ?? []).intersection(request.basis?.selectedConnectors ?? [])
        readOnly = request.steering.readOnly
        basis = request.basis
    }

    static func list(_ action: ComponentContextRead) -> Bool {
        let execution = action.descriptor["execution"]
        return execution?["adapter"] == .string("storage") && execution?["action"] == .string("list")
    }

    static func acceptsPageSize(_ descriptor: CJ) -> Bool {
        descriptor["input"]?["properties"]?["limit"]?["type"] == .string("integer")
    }

    static func pagedList(_ action: ComponentContextRead) -> Bool {
        list(action) && acceptsPageSize(action.descriptor)
    }

    func permits(_ action: ComponentContextRead) -> Bool {
        if readOnly && action.mutatingAction { return false }
        guard action.descriptor["execution"]?["adapter"] == .string("storage"),
              ["list", "get", "summary"].contains(action.descriptor["execution"]?["action"]?.text ?? "")
        else { return true }
        guard action.revision != nil else { return false }
        if action.explicit { return selected.contains(action.binding.id) }
        return basis?.permitsAreaTool(action.binding.id) == true
    }
}

/// One validated storage page. The adapter still validates its declared
/// schema and dataset access. Only a bounded scalar column leaves this step.
struct RecordRestriction: Sendable, Equatable {
    static let maximumRows = 100
    let target: SourceLocation
    let revision: Int
    let field: String?
    let offset: Int
    let limit: Int
    let requestedColumn: String?
    let cloudKey: String?
    private let filtered: Bool
    private let exactTitle: String?

    init(_ action: ComponentContextRead, input: CJ, column: String?, local: Bool) throws {
        let invalid = LookupFailure.invalidResponse
        guard ReadConditions.list(action), let stamp = action.revision,
              let schema = action.descriptor["input"], let params = input.objectValue,
              action.effects == "read", !action.mutatingAction,
              Set(params.keys).isSubset(of: ["filter","where","ids","sort","descending","limit","offset","fields","revision"]),
              params.keys.allSatisfy({ schema["properties"]?[$0] != nil }),
              input["revision"] == nil || input["revision"]?.intValue == stamp,
              (try? ComponentSchema.check(input, schema)) != nil else { throw invalid }
        target = action.location
        revision = stamp
        requestedColumn = column
        cloudKey = try local ? nil : Lookup(op: .read_operation, handle: nil, query: nil, filter: nil,
                                            input: input, column: column).key(for: action.location)
        if ReadConditions.pagedList(action) {
            guard let count = input["limit"]?.intValue, (1...Self.maximumRows).contains(count) else { throw invalid }
            limit = count
        } else {
            // This adapter defaults to 100. An unpaged remote operation
            // cannot promise an explicit page size.
            guard local, input["limit"] == nil else { throw invalid }
            limit = Self.maximumRows
        }
        offset = input["offset"]?.intValue ?? 0
        guard input["offset"] == nil || input["offset"]?.intValue != nil,
              (0...(Self.maximumRows - limit)).contains(offset) else { throw invalid }
        if let ids = input["ids"] {
            guard let list = ids.arrayValue, !list.isEmpty, list.count <= Self.maximumRows,
                  list.allSatisfy({ $0.stringValue?.isEmpty == false }),
                  Set(ids.strings).count == list.count else { throw invalid }
        }
        let names = action.listFieldNames.union(["id","version"])
        if let predicate = input["filter"] {
            guard let pairs = predicate.objectValue, !pairs.isEmpty,
                  Set(pairs.keys).isSubset(of: names) else { throw invalid }
        }
        if let predicate = input["where"] {
            guard let clauses = predicate.arrayValue, !clauses.isEmpty, clauses.count <= 16,
                  clauses.allSatisfy({ names.contains($0["field"]?.stringValue ?? "") }) else { throw invalid }
        }
        if let sort = input["sort"] {
            guard names.contains(sort.stringValue ?? "") else { throw invalid }
        } else if input["descending"] != nil { throw invalid }

        // An additional predicate (including ids) changes the meaning of an
        // empty result. Never describe such a query as a title-only check.
        filtered = input["filter"] != nil || input["where"] != nil || input["ids"] != nil
        if input["ids"] == nil, input["where"] == nil, input["filter"]?.objectValue?.count == 1 {
            exactTitle = input["filter"]?["title"]?.stringValue
        } else if input["ids"] == nil, input["filter"] == nil, let terms = input["where"]?.arrayValue,
                  terms.count == 1, terms[0]["field"] == .string("title"), terms[0]["op"] == .string("eq") {
            exactTitle = terms[0]["value"]?.stringValue
        } else {
            exactTitle = nil
        }

        if let fields = input["fields"] {
            guard column == nil, fields.arrayValue?.count == 1, let name = fields.strings.first,
                  action.listFieldNames.contains(name) else { throw invalid }
            field = name
        } else if let column {
            guard action.listFieldNames.contains(column) else { throw invalid }
            field = column
        } else {
            // Unspecified is never an instruction to return every column.
            field = action.listFieldNames.contains("title") ? "title" : nil
        }
    }

    // Copy only a bounded literal from the same approved question, never
    // another column, an attachment, a method, or model-supplied private text.
    private func titleLiteral(in question: String?) -> String? {
        guard let exactTitle, let question, (1...96).contains(exactTitle.utf8.count),
              !exactTitle.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains),
              !exactTitle.trimmingCharacters(in:.whitespaces).isEmpty,
              AgentProjection.displayable(exactTitle), CloudBoundary.classify(exactTitle) == .ordinary,
              CloudBoundary.classify(question) == .ordinary else { return nil }
        let bytes = Data(question.utf8)
        guard let range = bytes.range(of:Data(exactTitle.utf8)) else { return nil }
        return String(decoding:bytes[range],as:UTF8.self)
    }

    func project(_ result: CJ, question: String? = nil, keepingRowIDs: Bool = false) throws -> CJ {
        guard result["revision"]?.intValue == revision,
              let total = result["total"]?.intValue, total >= 0,
              let rows = result["items"]?.arrayValue,
              rows.count == min(limit, max(0,total - offset)),
              result["partial"] == nil || result["partial"] == .bool(offset > 0 || rows.count < total)
        else { throw CheckpointError() }
        var output: [String:CJ] = ["total": .int(total), "revision": .int(revision),
                                   "partial": .bool(offset > 0 || rows.count < total)]
        if filtered || offset > 0 || rows.count < total {
            // These are applied criteria, separate from the returned cells.
            // In particular total == 0 and an empty later page are distinct.
            var applied: [String:CJ] = ["filtered":.bool(filtered), "offset":.int(offset), "limit":.int(limit)]
            if let title = titleLiteral(in:question) { applied["titleEquals"] = .string(title) }
            output["applied"] = .object(applied)
        }
        if field != nil || keepingRowIDs {
            let cells = try rows.map { row -> CJ in
                var cell = [String:CJ]()
                if let field {
                    guard let value = row[field], value.arrayValue == nil, value.objectValue == nil
                    else { throw CheckpointError() }
                    cell[field] = value
                }
                // Only the host's verified continuation path needs row identity.
                if keepingRowIDs { cell["id"] = row["id"] }
                return .object(cell)
            }
            output["items"] = .array(cells)
        } else {
            output["count"] = .int(rows.count)
        }
        return .object(output)
    }

    // Keep small query/result pairs intact in the next lookup. If the page
    // is too large, omit the rows rather than cut a value at a byte boundary.
    static func planningExcerpt(_ receipt: String) throws -> String {
        guard receipt.utf8.count > 100 else { return receipt }
        guard var fields = (try? JSONDecoder().decode(CJ.self,from:Data(receipt.utf8)))?.objectValue else {
            return "[partial list receipt]"
        }
        guard receipt.utf8.count > 384 else { return receipt }
        fields["items"] = nil
        fields["rowsOmitted"] = .bool(true)
        return String(decoding:try JSONEncoder.sortedComponent(.object(fields)),as:UTF8.self)
    }

    // An older, wider preview must not re-enter a reply after an upgrade
    // or a change of instructions. Store only an integrity digest.
    static func proof(_ key: String, revision: Int, sequence: Int) throws -> String {
        try TaskBasis.fingerprint(["single-column-v1", key, String(revision), String(sequence)])
    }
}
