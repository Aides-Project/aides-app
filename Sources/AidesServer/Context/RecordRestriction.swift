import AidesCore
import Foundation

/// The table boundary is the frozen chooser grant. A Skill, a model
/// proposal and a message can never add a binding to this set.
struct ReadConditions: Sendable {
    let selected: Set<UUID>
    let readOnly: Bool

    init(_ request: ContextRequest) {
        selected = Set(request.selection?.approved ?? []).intersection(request.basis?.selectedConnectors ?? [])
        readOnly = request.steering.readOnly
    }

    static func list(_ action: ComponentContextRead) -> Bool {
        let execution = action.descriptor["execution"]
        return execution?["adapter"] == .string("storage") && execution?["action"] == .string("list")
    }

    static func pagedList(_ action: ComponentContextRead) -> Bool {
        list(action) && action.descriptor["input"]?["properties"]?["limit"]?["type"] == .string("integer")
    }

    func permits(_ action: ComponentContextRead) -> Bool {
        if readOnly && action.mutatingAction { return false }
        guard action.descriptor["execution"]?["adapter"] == .string("storage"),
              ["list", "get", "summary"].contains(action.descriptor["execution"]?["action"]?.text ?? "")
        else { return true }
        return selected.contains(action.binding.id) && action.explicit && action.revision != nil
    }
}

/// One validated storage page. The adapter still validates its declared
/// schema and dataset access. Only a bounded scalar column leaves this step.
struct RecordRestriction {
    static let maximumRows = 100
    let target: SourceLocation
    let revision: Int
    let field: String?
    let offset: Int
    let limit: Int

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

    func project(_ result: CJ) throws -> CJ {
        guard result["revision"]?.intValue == revision,
              let total = result["total"]?.intValue, total >= 0,
              let rows = result["items"]?.arrayValue,
              rows.count == min(limit, max(0,total - offset)),
              result["partial"] == nil || result["partial"] == .bool(offset > 0 || rows.count < total)
        else { throw CheckpointError() }
        var output: [String:CJ] = ["total": .int(total), "revision": .int(revision),
                                   "partial": .bool(offset > 0 || rows.count < total)]
        if let field {
            let cells = try rows.map { row -> CJ in
                guard let value = row[field], value.arrayValue == nil, value.objectValue == nil
                else { throw CheckpointError() }
                return .object([field:value])
            }
            output["items"] = .array(cells)
        } else {
            output["count"] = .int(rows.count)
        }
        return .object(output)
    }

    // An older, wider preview must not re-enter a reply after an upgrade
    // or a change of instructions. Store only an integrity digest.
    static func proof(_ key: String, revision: Int, sequence: Int) throws -> String {
        try TaskBasis.fingerprint(["single-column-v1", key, String(revision), String(sequence)])
    }
}
