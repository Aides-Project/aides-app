import AidesCore
import Foundation

extension ContextRequest {
    /// The current grants authorize a binding and schema. A previous
    /// one-shot selection must keep its original first-hundred envelope.
    var permitsListPaging: Bool {
        permitsContinuedPlanning && (basis?.defaultTools == true || continuingTeam)
    }
}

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
    static let legacyEnd = 100
    static let maximumRows = 500 // DatasetQuery's list limit. Declared schemas can narrow it further.
    static let receiptBytes = 8192
    // ComponentJSON represents integers as Double. A cursor and its page
    // end must remain unambiguous after encoding and checkpoint recovery.
    static let maximumPosition = (1 << 53) - 1
    let target: SourceLocation
    let revision: Int
    let field: String?
    let offset: Int
    let limit: Int
    let requestedColumn: String?
    let cloudKey: String?
    private let filtered: Bool
    private let exactTitle: String?
    private let filterFields: [String]
    private let offsetSchema: CJ?

    // Run the structural checks for every selector while resolving the
    // entire batch. In particular an open "filter": object in an operation
    // schema does not make arbitrary columns or value types permissible.
    private static func checkPredicates(_ input: CJ, on action: ComponentContextRead) throws {
        let invalid = LookupFailure.invalidResponse
        let selectors = action.listSelectors
        func check(_ name: String, _ value: CJ) throws {
            guard let spec = selectors[name],
                  value == .null || (try? ComponentSchema.check(value, spec)) != nil else { throw invalid }
        }
        let pairs = input["filter"]?.objectValue
        if input["filter"] != nil {
            guard let pairs, !pairs.isEmpty, pairs.count <= 16 else { throw invalid }
            for (name, value) in pairs { try check(name, value) }
        }
        if let predicate = input["where"] {
            guard let clauses = predicate.arrayValue, !clauses.isEmpty,
                  clauses.count + (pairs?.count ?? 0) <= 16 else { throw invalid }
            for clause in clauses {
                guard clause.objectValue?.count == 3, let name = clause["field"]?.stringValue,
                      let op = clause["op"]?.stringValue, let value = clause["value"] else { throw invalid }
                switch op {
                case "contains":
                    guard selectors[name]?["type"] == .string("string"), selectors[name]?["format"] == nil,
                          let text = value.stringValue, (1...256).contains(text.count) else { throw invalid }
                case "eq", "ne": try check(name, value)
                case "lt", "lte", "gt", "gte":
                    guard value != .null else { throw invalid }
                    try check(name, value)
                default: throw invalid
                }
            }
        }
        if let sort = input["sort"] {
            guard let name = sort.stringValue, selectors[name] != nil,
                  input["descending"] == nil || input["descending"]?.boolValue != nil else { throw invalid }
        } else if input["descending"] != nil { throw invalid }
    }

    init(_ action: ComponentContextRead, input: CJ, column: String?, local: Bool,
         permitsPaging: Bool = false) throws {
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
        let maximum = permitsPaging ? Self.maximumRows : Self.legacyEnd
        if ReadConditions.pagedList(action) {
            guard let count = input["limit"]?.intValue, (1...maximum).contains(count) else { throw invalid }
            limit = count
        } else {
            // This adapter defaults to 100. An unpaged remote operation
            // cannot promise an explicit page size.
            guard local, input["limit"] == nil else { throw invalid }
            limit = Self.legacyEnd
        }
        offset = input["offset"]?.intValue ?? 0
        offsetSchema = schema["properties"]?["offset"]
        let end = permitsPaging ? Self.maximumPosition : Self.legacyEnd
        guard input["offset"] == nil || input["offset"]?.intValue != nil,
              (0...(end - limit)).contains(offset) else { throw invalid }
        if let ids = input["ids"] {
            guard action.listSelectors["id"] != nil,
                  let list = ids.arrayValue, !list.isEmpty, list.count <= maximum,
                  list.allSatisfy({ $0.stringValue?.isEmpty == false }),
                  Set(ids.strings).count == list.count else { throw invalid }
        }
        try Self.checkPredicates(input, on: action)

        // An additional predicate (including ids) changes the meaning of an
        // empty result. Never describe such a query as a title-only check.
        filtered = input["filter"] != nil || input["where"] != nil || input["ids"] != nil
        // Keep only schema names already visible in the matching menu.
        // Never echo model-provided values, host row ids or query fragments.
        if input["ids"] == nil, input["where"] == nil, let pairs = input["filter"]?.objectValue,
           Set(pairs.keys).isSubset(of: action.listFilterNames) {
            filterFields = pairs.keys.sorted()
        } else {
            filterFields = []
        }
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
            if total == 0, !filterFields.isEmpty {
                applied["filterFields"] = .array(filterFields.map(CJ.string))
                if let field { applied["returnColumn"] = .string(field) }
            }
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

    /// Current paged grants only, after column selection and AgentProjection.
    /// The normal page target must not become a byte ceiling on a scalar
    /// already accepted by the dataset. Keep at least the first whole cell:
    /// the model window can fit it directly or page its checked tool document.
    /// No extra identifiers or columns are eligible for that exception.
    func projectedReceipt(_ projected: CJ, bytes: Data) throws -> (excerpt: String, clipped: Bool) {
        guard bytes.count > Self.receiptBytes else { return (String(decoding: bytes, as: UTF8.self), false) }
        guard var fields = projected.objectValue, let rows = fields.removeValue(forKey: "items")?.arrayValue,
              !rows.isEmpty, rows.count <= limit, let field,
              let first = rows.first?.objectValue, first.count == 1, let scalar = first[field],
              scalar.arrayValue == nil, scalar.objectValue == nil else { throw CheckpointError() }
        if rows.count == 1 { return (String(decoding: bytes, as: UTF8.self), false) }

        // Offsets always count complete rows. For a long first cell, retain
        // the normal continuation metadata together with that one value.
        fields["partial"] = .bool(true)
        fields["offset"] = .int(offset)
        fields["requestedLimit"] = .int(limit)
        var count = 0
        var available = Self.receiptBytes
        for row in rows {
            try Task.checkCancellation()
            let cost = try JSONEncoder.sortedComponent(row).count + 1
            guard cost <= available else { break }
            available -= cost
            count += 1
        }
        count = max(1, count)
        while true {
            var preview = fields
            preview["items"] = .array(Array(rows.prefix(count)))
            preview["returnedRows"] = .int(count)
            if let offsetSchema, (try? ComponentSchema.check(.int(offset + count), offsetSchema)) != nil {
                preview["nextOffset"] = .int(offset + count)
            } else {
                preview["rowsOmitted"] = .bool(true)
            }
            let data = try JSONEncoder.sortedComponent(.object(preview))
            if count == 1 || data.count <= Self.receiptBytes { return (String(decoding: data, as: UTF8.self), true) }
            count -= 1
        }
    }

    // Current planners fit a complete authorized page or fold it as one
    // preview. Keep the original envelope for one-shot legacy readers.
    static func planningExcerpt(_ receipt: String, legacy: Bool = false) throws -> String {
        let marker = " [partial result]"
        let body = receipt.hasSuffix(marker) ? receipt.dropLast(marker.count) : receipt[...]
        guard var fields = (try? JSONDecoder().decode(CJ.self,from:Data(body.utf8)))?.objectValue else {
            return "[Incomplete list receipt. Request a smaller page or another allowed column.]"
        }
        guard legacy && receipt.utf8.count > 384 else { return receipt }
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
