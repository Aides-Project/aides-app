import AidesCore
import Foundation

/// A forward-only chain of storage list pages. Nothing is interpreted as a
/// program or a template. Each match is a *value* in a declared equality
/// filter; no data can become a handle, field, operation or new proposal.
struct CompositeRead: Sendable {
    static let guide = """
    Optional host join: {"compose":[{"handle":"A","input":{"limit":20},"column":"key"},{"handle":"B","input":{"limit":10},"match":"name","column":"value"}]}. Use advertised storage list handles and their input, filter and column names. Each later match adds an equality filter per distinct value in the previous page(s); limit/offset per value. Only final cells return. parentRows are [branch, zero-based row offset] from the prior step of that join. Root recheck:true reads again.
    """

    enum Failure: String, Error {
        case shape = "Expected only compose with two or more list steps and optional recheck boolean."
        case fields = "Each step requires handle, input and column. Only later steps require match (a filter field on that step)."
        case menu = "The requested join or storage list is not available in this menu."
        case column = "Use a listed output column and compatible, unused filter field for match."
        case input = "Invalid list input. Check filter fields, value types, limit and offset."
        case key = "An intermediate value cannot be used as a safe equality filter. No dependent read ran."
        case unavailable = "The storage page could not be verified. No further reads ran."
    }

    struct Step: Sendable {
        let handle: String
        let action: ComponentContextRead
        let input: CJ
        let column: String
        let match: String?

        func query(value: CJ?, local: Bool, paging: Bool) throws -> Query {
            var resolved = input
            if let value {
                guard let match, var params = input.objectValue else { throw Failure.fields }
                var pairs = input["filter"]?.objectValue ?? [:]
                guard pairs[match] == nil else { throw Failure.column }
                pairs[match] = value
                params["filter"] = .object(pairs)
                resolved = .object(params)
            }
            do {
                try CloudBoundary.validate(String(decoding: try JSONEncoder.sortedComponent(resolved), as: UTF8.self),
                                           local: true)
                let page = try RecordRestriction(action, input: resolved, column: column, local: local, permitsPaging: paging)
                let key = try Lookup(op: .read_operation, handle: nil, query: nil, filter: nil,
                                     input: resolved, column: column).key(for: action.location)
                return Query(input: resolved, page: page, gatewayKey: key)
            } catch { throw value == nil ? Failure.input : Failure.key }
        }
    }

    struct Query: Sendable {
        let input: CJ
        let page: RecordRestriction
        let gatewayKey: String
    }

    /// Match DatasetQuery's ComponentJSON equality (including canonically
    /// equivalent Swift strings), rather than comparing serialized bytes.
    enum Link: Hashable, Sendable {
        case text(String), number(Double), flag(Bool)

        init(_ value: CJ) throws {
            switch value {
            case .string(let text): self = .text(text)
            case .number(let number): self = .number(number)
            case .bool(let flag): self = .flag(flag)
            default: throw Failure.key
            }
        }
    }

    let steps: [Step]
    let recheck: Bool
    let identity: String
    let coverage: String

    static func eligible(_ action: ComponentContextRead) -> Bool {
        action.workspaceSafeList && !action.accountBound && !action.privateTurn && !action.managedUse &&
        !action.mutatingAction && action.effects == "read" && action.descriptor["execution"]?["proposes"] == nil &&
        ReadConditions.pagedList(action) && action.storageDataset != nil && !action.listFieldNames.isEmpty
    }

    /// Do not use a second, less strict JSON decoder to fish a chain out of
    /// an invalid frame. A malformed request may receive syntax feedback only.
    static func envelope(_ output: String) throws -> [String: CJ]? {
        guard let root = try? ComponentJSONDocument.decode(Data(output.utf8), path: "compose").objectValue else {
            if output.contains("\"compose\"") { throw Failure.shape }
            return nil
        }
        return root["compose"] == nil ? nil : root
    }

    init(_ root: [String: CJ], local: Bool, paging: Bool, sequence: Int,
         resolve: (String) -> ComponentContextRead?) throws {
        guard Set(root.keys).isSubset(of: ["compose", "recheck"]),
              root["recheck"] == nil || root["recheck"]?.boolValue != nil,
              let chain = root["compose"]?.arrayValue, chain.count >= 2 else { throw Failure.shape }
        recheck = root["recheck"] == .bool(true)
        var prepared = [Step]()
        var parts = ["compose-v1", String(sequence)]
        var scope = ["compose-pages-v1", String(sequence)]
        for element in chain {
            let expected: Set<String> = prepared.isEmpty ? ["handle", "input", "column"] : ["handle", "input", "match", "column"]
            guard let fields = element.objectValue, Set(fields.keys) == expected,
                  let name = element["handle"]?.stringValue, let input = element["input"], var args = input.objectValue,
                  let column = element["column"]?.stringValue else { throw Failure.fields }
            guard let action = resolve(name), Self.eligible(action) else { throw Failure.menu }
            guard action.listFieldNames.contains(column) else { throw Failure.column }
            let match = element["match"]?.stringValue
            if let prior = prepared.last {
                guard let match, action.listFilterNames.contains(match),
                      input["filter"]?[match] == nil,
                      (input["filter"]?.objectValue?.count ?? 0) + (input["where"]?.arrayValue?.count ?? 0) < 16,
                      let source = prior.action.listSelectors[prior.column]?["type"]?.stringValue,
                      let target = action.listSelectors[match]?["type"]?.stringValue,
                      source == target || (source == "integer" && target == "number") else { throw Failure.column }
            }
            let step = Step(handle: name, action: action, input: input, column: column, match: match)
            // Validate every static argument even when an earlier page may be empty.
            _ = try step.query(value: nil, local: local, paging: paging)
            if args["offset"] == .int(0) { args["offset"] = nil }
            let operation = [try TaskBasis.fingerprint(action.location), column, match ?? "", String(action.revision ?? -1)]
            parts += operation + [try TaskBasis.fingerprint(CJ.object(args))]
            args["limit"] = nil
            args["offset"] = nil
            scope += operation + [try TaskBasis.fingerprint(CJ.object(args))]
            prepared.append(step)
        }
        steps = prepared
        identity = try TaskBasis.fingerprint(parts)
        coverage = try TaskBasis.fingerprint(scope)
    }

    func key(step: Int, index: Int, repeatID: String = "") throws -> String {
        try TaskBasis.fingerprint([identity, String(step), String(index), repeatID])
    }

    struct Parent: Codable, Hashable, Sendable {
        let branch: Int
        let offset: Int
    }

    struct Trace: Codable, Sendable {
        let join: UUID
        let step: Int
        let branch: Int
        let intermediate: Bool
        let parents: [Parent]

        struct Key: Hashable {
            let join: UUID
            let step: Int
            let branch: Int
        }

        var key: Key { Key(join: join, step: step, branch: branch) }

        func origins(in branches: [Key: VerifiedEvidence.Read]) throws -> [SourceLocation]? {
            if step == 1 {
                guard branch == 1, intermediate, parents.isEmpty else { throw CheckpointError() }
                return nil
            }
            guard !parents.isEmpty, Set(parents).count == parents.count else { throw CheckpointError() }
            var found: [SourceLocation]?
            for parent in parents {
                let key = Key(join: join, step: step - 1, branch: parent.branch)
                guard let read = branches[key], read.composition?.intermediate == true, let target = read.target,
                      let page = read.page, (page.start..<page.end).contains(parent.offset) else { throw CheckpointError() }
                var origins = read.compositeOrigins ?? []
                if !origins.contains(target) { origins.append(target) }
                guard found == nil || found == origins else { throw CheckpointError() }
                found = origins
            }
            return found
        }
    }

    struct Input {
        let value: CJ?
        var parents: [Parent]
    }

    /// Values are retained only in the executing stack frame. Even the
    /// intermediate receipt has counts and pagination, never the join keys.
    struct Result {
        let preview: String
        let digest: String
        let outcome: VerifiedEvidence.Outcome
        let next: [CJ]
        let count: Int
        let blocked: Bool
        let trace: Trace
        let coveredRows: Int
        let total: Int

        init(raw: CJ, page: RecordRestriction, step: Int, index: Int, final: Bool, local: Bool,
             join: UUID, parents: [Parent]) throws {
            let projection = try page.project(raw)
            let safe = try local ? AgentProjection.localResult(projection) : AgentProjection.publicResult(projection)
            guard let column = page.field, let total = safe["total"]?.intValue,
                  let cells = safe["items"]?.arrayValue else { throw Failure.unavailable }
            var links = [CJ]()
            var invalid = false
            if !final {
                for cell in cells {
                    guard let key = cell[column], key != .null, key != .string("[withheld]"),
                          key.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true,
                          try AgentProjection.publicResult(key) == key else {
                        invalid = true
                        break
                    }
                    links.append(key)
                }
            }
            let unavailable = invalid || cells.contains { $0[column] == nil || $0[column] == .string("[withheld]") }
            let partial = safe["partial"] == .bool(true) || unavailable
            trace = Trace(join: join, step: step + 1, branch: index + 1, intermediate: !final, parents: parents)
            var record: [String: CJ] = [
                "join": .id(join), "step": .int(trace.step), "branch": .int(trace.branch), "total": .int(total),
                "revision": .int(page.revision), "offset": .int(page.offset), "count": .int(cells.count),
                "partial": .bool(partial), "intermediate": .bool(!final)
            ]
            if !parents.isEmpty {
                record["parentRows"] = .array(parents.map { .array([.int($0.branch), .int($0.offset)]) })
            }
            if final { record["items"] = .array(cells) }
            if invalid { record["blocked"] = .bool(true) }
            let data = try JSONEncoder.sortedComponent(.object(record))
            digest = LocalImport.digest(data)
            // Only actual cells can be shortened to a page of whole rows.
            // Keep the complete parent set even when a value occurs many times.
            let clipped: Bool
            if final && !cells.isEmpty {
                (preview, clipped) = try page.projectedReceipt(.object(record), bytes: data)
            } else {
                preview = String(decoding: data, as: UTF8.self)
                clipped = false
            }
            self.total = total
            if unavailable {
                coveredRows = 0
            } else if clipped {
                coveredRows = try RecordRestriction.retainedRows(preview, in: cells)
            } else {
                coveredRows = cells.count
            }
            outcome = partial || clipped ? .partial : total == 0 ? .noMatch : .hit
            next = invalid ? [] : links
            count = cells.count
            blocked = invalid
        }
    }
}

extension CompositeRead {
    /// The action key binds the whole plan and the branch ordinal rather
    /// than a reusable lookup with an inferred argument. Each accepted page
    /// gets the standard recovery proof, never authority for a later write.
    static func journal(_ result: Result, step: Step, query: Query, key: String, pin: ContextRequest,
                        store: StateStore<ServerState>, registry: ComponentRegistry, local: Bool,
                        dependencies: Set<SourceUse>) async throws -> (VerifiedEvidence.Read, String) {
        let target = step.action.location
        let digest = result.digest
        let id = try OperationGateway.operationID(TaskBasis.fingerprint([pin.taskID.uuidString, key, "preview"]))
        let committed = try await store.update { state in
            try Task.checkCancellation()
            guard state.context.requests[pin.taskID]?.steering == pin.steering else { throw SteeringChanged() }
            let access = try TurnAccess(pin, state: state, registry: registry, local: local)
            try access.validate(dependencies, verifyFiles: true, in: state)
            guard let dataset = step.action.storageDataset else { throw Failure.unavailable }
            let row = CJ.object(["source": .string("agent"), "task": .id(pin.taskID),
                "binding": .id(target.id), "actionKey": .string(key), "status": .string("excerpt"),
                "preview": .string(result.preview), "resultDigest": .string(digest),
                "previewDataset": .id(dataset), "previewRevision": .int(query.page.revision)])
            state.components.receipts[id] = row
            return row
        }
        #if DEBUG
        ListReadProbe.observeReceipt?(id, committed)
        #else
        _ = committed
        #endif
        let position = "operation/" + step.action.id + "/" + String(query.page.revision) + "/" + digest
        let location = SourceLocation(target.id, version: target.version, position: position)
        let excerpt = result.preview + (result.outcome == .partial ? " [partial result]" : "")
        var receipt = VerifiedEvidence.Read(operation: .read_operation, target: target, fingerprint: key,
            outcome: result.outcome, points: [.init(location, excerpt)])
        receipt.titleRestriction = try RecordRestriction.proof(key, revision: query.page.revision,
                                                                 sequence: pin.steering.sequence)
        receipt.composition = result.trace
        return (receipt, excerpt)
    }
}

extension RecordRestriction {
    /// Count the exact rows retained in this receipt, never the number of
    /// fetched rows. A truncated string cannot prove coverage of its cell.
    static func retainedRows(_ excerpt: String, in cells: [CJ]) throws -> Int {
        let saved = try JSONDecoder().decode(CJ.self, from: Data(excerpt.utf8))
        guard let rows = saved["items"]?.arrayValue, saved["returnedRows"] == .int(rows.count),
              !rows.isEmpty, rows.count < cells.count, cells.starts(with: rows) else { throw CheckpointError() }
        return rows.count
    }

    /// A selection includes the revision and solved filter but never stores
    /// either a literal or a transient handle. Ranges can span attempts.
    func coverage(input: CJ, target: SourceLocation, scope: String, total: Int, rows: Int) throws
        -> VerifiedEvidence.Read.Page? {
        guard var arguments = input.objectValue, let field, rows > 0, rows <= limit,
              total <= Self.maximumPosition, offset + rows <= total else { return nil }
        arguments["limit"] = nil
        arguments["offset"] = nil
        let group = try TaskBasis.fingerprint([scope, TaskBasis.fingerprint(target), String(revision),
                                               field, TaskBasis.fingerprint(CJ.object(arguments))])
        return .init(group: group, start: offset, end: offset + rows, total: total)
    }
}
