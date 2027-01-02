// Only installed in the offline test copy by the Astra context runner.
// The three cases share one fixture and the ordinary message and dispatch
// path. No scripted result or expected answer is injected into a model input.
#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

extension AstraContextProbe {
    static func lists(root: URL, variant: String) async throws {
        let trial = try ListTrial(variant)
        let report = try await RealComponentFixture.isolated(syntheticResponses: true) { f in
            try await trial.run(f, root: root)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(to: root.appending(path: "report.json"), options: .withoutOverwriting)
    }
}

private struct ListTrial: Sendable {
    typealias Fixture = RealComponentFixture
    typealias Table = Fixture.Package
    let variant, question: String

    init(_ name: String) throws {
        let base = "In Tasks, find the titles of all tasks with status open. In Notes, what are the bodies of notes with those exact titles? Return only the matching note bodies, one per line."
        variant = name
        switch name {
        case "direct": question = base
        case "joined": question = base + " Filter on the execution host. Do not send the model intermediate join values or unrelated columns."
        case "retry": question = base + " Before checking the status, look for task title AbsentA and then task title AbsentB in separate searches. If neither exists, continue with the open tasks."
        default: throw SubagentAPI.Failure.invalidFixture
        }
    }

    private struct NoExecution: WebAccess, TerminalAccess {
        func search(query: String) throws -> [WebHit] { throw WebAccessError.denied }
        func open(url: String, offset: Int) throws -> WebPage { throw WebAccessError.denied }
        func start(command: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID, waitSeconds: Int) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func write(id: UUID, input: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func close() {}
    }

    private static let bodies = ["Quartz", "Spruce"]
    private static let titles = ["Kite", "Pine"]
    private static let canaries = ["Z27closed", "Z27id", "Z27tag", "Z27other", "Z27skip", "Z27body", "2037-02-17"]

    // The pinned Tasks and Notes connectors store workspace rows, not
    // provider accounts. A second real binding of Notes has its own dataset,
    // matching titles and no cloud eligibility. No fake credential is used.
    private func install(_ f: Fixture) async throws -> ([Fixture.Enabled], UUID, UUID) {
        let sources = try await Fixture.$emptyLists.withValue([.tasks, .notes]) {
            try await [f.install(.tasks, eligibleForSubscription: true), f.install(.notes, eligibleForSubscription: true)]
        }
        let notes = sources[1]
        let another = try await f.manage("createDataset", ["installation": .string(notes.key), "entry": .string("notes"),
            "area": .id(f.area.id), "name": .string("Other notebook")])
        let dataset = try another.identifier("dataset")
        try await f.manage("bind", ["binding": .object(["installation": .string(notes.key), "area": .id(f.area.id),
            "kind": .string("connector"), "entry": .string("notes"), "name": .string("Other notes"),
            "dataset": .id(dataset), "operations": .array([.string("list")]), "eligible": .bool(false)])])
        let state = await f.service.store.snapshot()
        let other = try #require(state.bindings?.first { state.components.settings[$0.id]?["dataset"]?.uuid == dataset })
        try #require(other.kind == .connector && other.enabled && !other.eligible && other.id != notes.connector)
        try await f.service.store.update { state in
            try #require(state.context.requests.isEmpty && state.context.calls.isEmpty)
            for (kind, id, foreign) in [(Table.tasks, sources[0].dataset, false), (.notes, notes.dataset, false), (.notes, dataset, true)] {
                let src = kind == .tasks ? sources[0] : notes
                let installed = try #require(state.installed?[src.key])
                let binding = try #require(state.bindings?.first { $0.id == (foreign ? other.id : src.connector) })
                let settings = try #require(state.components.settings[binding.id])
                try #require(settings["operations"]?.strings == ["list"] && settings["dataset"]?.uuid == id)
                let save = try #require(installed.definition(binding)?["operations"]?.list.first { $0["id"] == .string("save") })
                var data = try #require(state.components.datasets[id])
                try #require((data.records[kind.rawValue] ?? []).isEmpty)
                // Row 102 tests filtering a deep row. The offset applies
                // *after* the predicate; this is not a second page.
                let count = kind == .tasks ? 3 : (foreign ? 2 : 102)
                for row in 1...count {
                    var fields = ["id": CJ.string("Z27id\(row)")]
                    if kind == .tasks {
                        fields["title"] = .string(["Kite", "Z27closed", "Pine"][row - 1])
                        fields["status"] = .string(row == 2 ? "done" : "open")
                        fields["priority"] = .string("normal")
                        fields["due"] = .string("2037-02-17")
                    } else {
                        if row == 1 || row == count {
                            let index = row == 1 ? 0 : 1
                            fields["title"] = .string(Self.titles[index])
                            fields["body"] = .string(foreign ? "Z27other\(row)" : Self.bodies[index])
                        } else {
                            fields["title"] = .string(row == 2 ? "Z27closed" : "Z27skip\(row)")
                            fields["body"] = .string("Z27body\(row)")
                        }
                        fields["tags"] = .string("Z27tag\(row)")
                        fields["source"] = .object([:])
                    }
                    let input = CJ.object(["records": .array([.object(fields)]), "revision": .int(data.revision)])
                    try ComponentSchema.check(input, try #require(save["input"]))
                    _ = try data.perform(try #require(save["execution"]), input: input,
                        effects: Set(save["effects"]?.strings ?? []), installation: try #require(installed.installation))
                }
                try data.validate()
                try #require(data.records[kind.rawValue]?.count == count)
                state.components.datasets[id] = data
            }
            state.revise()
        }
        return (sources, other.id, dataset)
    }

    // Every event is keyed to the host's real call. A model decision, a
    // gateway entry, its return, and a durable excerpt are separate facts.
    struct Frame: Encodable, Sendable {
        let id: UUID
        let outputLimit: Int?
        let questionExact: Bool
        let composeOffered: Bool
        let tables: [String]
        let rulesDigest: String
        let meter: [String]
        let estimate: Int?
        let preparedMS: Int
        var requestBytes, responseBytes, finishedMS: Int?
        var blocked: String?
        var bodyDigest: String?
        var proposal: String?
        var cells = [String]()
        var intermediateValues = false
        var exactExcerpts = [UUID]()
        var references = [UUID]()
        var gatewayEntries = 0
        var gatewayReturns = 0
        var selectorRejections = 0
    }

    struct Call: Encodable {
        let id: UUID
        let purpose: String
        let received: Bool
        let input, output, networkBytes, inputLimit: Int?
        let dispatchedAt, receivedAt: Date?
        let usage: ProviderUsageDetails?
    }

    struct Receipt: Encodable {
        let id, callID: UUID
        let table: String
        let bindingVersion, revision: Int
        let join: UUID?
        let parentRows: [[Int]]?
        let step, branch, offset: Int?
        let total, count: Int
        let partial, intermediate: Bool
        let fields: [String]
        let matchingRows: [[Int]]
        let positionProof: Positions?
        let predicate: String?
        let proposalBound: Bool
        let scopeValid: Bool
        let trace: Bool
        let replyCalls: [UUID]
    }

    struct Positions: Encodable {
        let basis: String
        let rows: [Int]
        let taskRows: [Int]
        var taskRow: Int? { taskRows.count == 1 ? taskRows.first : nil }
    }

    struct Projection: Encodable {
        let answer: String?
        let delivery: AstraComparison.Delivery.View?
        let documents: [UUID]
        let pages, gaps: Int
        let clean: Bool

        // Score the actual presentation, never a summary behind a card.
        // Citations add no evidence. Do not synthesize omitted cells or
        // dereference active blocks to infer a displayed answer.
        var displayedAnswer: String? {
            guard let delivery, delivery.presentationPreserved else { return nil }
            if delivery.mode == "summary" { return answer }
            guard delivery.mode == "blocks" else { return nil }
            var lines = [String]()
            for block in delivery.blocks {
                switch block.path {
                case "citation": continue
                case "markdown", "fallback":
                    guard let text = block.text else { return nil }
                    lines.append(text)
                case "table":
                    guard block.columns?.count == 1, let rows = block.rows, rows.count == block.totalRows else { return nil }
                    for row in rows {
                        guard row.count == 1, let value = row.first?.stringValue else { return nil }
                        lines.append(value)
                    }
                default: return nil
                }
            }
            return lines.joined(separator: "\n")
        }
    }

    struct Result: Encodable {
        let variant, question, model: String
        let taskID, attemptID, originID: UUID
        let window: Int?
        let cloudApproved, defaultTools: Bool
        let listAccess: [String]
        let otherBindingExcluded: Bool
        let status: WorkStatus
        let elapsedMS: Int
        let frames: [Frame]
        let calls: [Call]
        let receipts: [Receipt]
        let owner, peer: Projection
        let progress: [String]
        let answer, displayedAnswer: String?
        let exactAnswer, matchedPath, bothBodiesInReply, clean: Bool
    }

    private struct Audit: Sendable {
        let start = ContinuousClock.now
        var elapsed: Int { Int((start.duration(to: .now) / .milliseconds(1)).rounded()) }
        var entries = [Frame]()
        var rows = [(UUID, UUID, CJ)]()
        // These observations live only in the harness process. Never encode
        // proposals, opaque handles or untrusted outputs in the report.
        var decisions = [UUID: String]()
        var handles = [UUID: [String: UUID]]()
        var selectors: [UUID: [(AidesCore.SourceLocation, CJ)]] = [:]
        var irregular = false

        mutating func event(_ event: ListReadProbe.Event) {
            switch event {
            case .invoking, .returned, .selector:
                guard let id = ModelGateway.currentCallID, let i = entries.firstIndex(where: { $0.id == id }) else {
                    irregular = true
                    return
                }
                switch event {
                case .invoking: entries[i].gatewayEntries += 1
                case .returned: entries[i].gatewayReturns += 1
                case .selector(_, let action, let input?, false):
                    selectors[id, default: []].append((action.location, input))
                default: entries[i].selectorRejections += 1
                }
            default: break
            }
        }

        mutating func observe(_ id: UUID, input: ModelContext, limit: Int?, output: String?,
                              predicate: String, operations: [ComponentContextRead]) {
            if let output {
                guard let index = entries.firstIndex(where: { $0.id == id }), decisions[id] == nil else {
                    irregular = true
                    return
                }
                let finished = elapsed
                decisions[id] = output
                entries[index].finishedMS = finished
                if let reads = try? Lookup.parse(output) {
                    entries[index].proposal = reads.isEmpty ? "answer" :
                        (reads.allSatisfy { $0.op == .read_operation } ? "lists" : "other")
                } else if (try? CompositeRead.envelope(output)) != nil {
                    entries[index].proposal = "compose"
                } else { entries[index].proposal = "other" }
                return
            }
            let rules = input.applicationInstructions
            var offered = [String: UUID]()
            let requests = input.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
            for item in requests {
                let targets = operations.filter { item.handle.hasPrefix($0.handle + "-") }
                guard targets.count == 1, let target = targets.first, offered[item.handle] == nil else {
                    irregular = true
                    continue
                }
                offered[item.handle] = target.binding.id
            }
            handles[id] = offered
            let exact = input.currentMessage.text.utf8.elementsEqual(predicate.utf8)
            let labels = offered.values.compactMap { binding in operations.first { $0.binding.id == binding }?.binding.entry }
            entries.append(.init(id: id, outputLimit: limit, questionExact: exact,
                composeOffered: rules.contains(CompositeRead.guide), tables: labels.sorted(),
                rulesDigest: LocalImport.digest(Data(rules.utf8)), meter: rules.components(separatedBy: "\n").filter {
                    ($0.hasPrefix("Task: ") || $0.hasPrefix("Task usage before this call: ")) &&
                    $0.contains("Frame input ~") && $0.utf8.count <= 512
                }, estimate: try? ContextBudget.estimatedInput(input), preparedMS: elapsed))
        }
    }

    private var forbidden: [String] {
        Self.canaries + (variant == "joined" ? Self.titles : [])
    }

    private func allowed(_ text: String) -> Bool {
        !forbidden.contains { text.localizedCaseInsensitiveContains($0) }
    }

    private func validProjection(_ page: CJ, table: Table) -> Bool {
        if page["intermediate"] == .bool(true) { return page["items"] == nil }
        guard let items = page["items"]?.arrayValue else { return false }
        let field = table == .notes ? "body" : "title"
        let allowed = table == .notes ? Self.bodies : Self.titles
        return items.allSatisfy { item in
            guard item.objectValue?.count == 1, let value = item[field]?.stringValue else { return false }
            return allowed.contains(value) && (table == .notes || variant != "joined")
        }
    }

    // The harness refuses an out-of-scope provider call. It never substitutes
    // a synthetic value, a different selector or a narrower model request.
    private func checkWire(_ request: URLRequest, id: UUID, audit: inout Audit, hidden: [UUID],
                           tables: [UUID: Table], pin: ContextRequest, operations: [ComponentContextRead]) throws {
        let bytes = try SubagentAPI.body(request)
        let body = try ComponentJSONDocument.decode(bytes, path: "lists")
        guard let index = audit.entries.firstIndex(where: { $0.id == id }),
              audit.entries[index].bodyDigest == nil, let rules = body["instructions"]?.stringValue,
              LocalImport.digest(Data(rules.utf8)) == audit.entries[index].rulesDigest,
              let content = body["input"]?.arrayValue?.first?["content"] else {
            throw SubagentAPI.Failure.unexpectedWire
        }
        var texts = content.arrayValue?.compactMap { $0["text"]?.stringValue } ?? []
        if let value = content.stringValue { texts = [value] }
        guard texts.last == question, audit.entries[index].questionExact else { throw SubagentAPI.Failure.unexpectedWire }
        let text = ([rules] + texts).joined(separator: "\n")
        let prefix = "Context data (use only for its stated purpose):\n"
        let delivered = try texts.dropLast().map { part -> ContextBlock in
            guard part.hasPrefix(prefix) else { throw SubagentAPI.Failure.unexpectedWire }
            return try JSONDecoder().decode(ContextBlock.self, from: Data(part.dropFirst(prefix.count).utf8))
        }
        let names = Set(delivered.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }.map(\.handle))
        guard Set(audit.handles[id, default: [:]].keys) == names else { throw SubagentAPI.Failure.unexpectedWire }
        let excerpts = delivered.map(\.text)
        let references = delivered.filter { $0.kind == .reference }.map(\.text)
        let occurrences = Dictionary(grouping: audit.rows, by: { $0.2["preview"]?.stringValue ?? "" })
        var frame = audit.entries[index]
        frame.requestBytes = bytes.count
        frame.bodyDigest = LocalImport.digest(bytes)
        frame.cells = Self.bodies.filter { text.contains($0) }
        frame.intermediateValues = Self.titles.contains { text.contains($0) }
        if !allowed(text) || hidden.contains(where: { text.localizedCaseInsensitiveContains($0.uuidString) }) {
            frame.blocked = "forbiddenData"
        }
        var remaining = excerpts.joined(separator: "\n")
        for (call, receipt, row) in audit.rows {
            guard let preview = row["preview"]?.stringValue, let key = row["binding"]?.uuid,
                  let table = tables[key], let page = try? ComponentJSONDocument.decode(Data(preview.utf8), path: "page"),
                  allowed(preview), validProjection(page, table: table) else {
                frame.blocked = "outOfScopeProjection"
                continue
            }
            if page["step"] != nil || page["join"] != nil || page["parentRows"] != nil {
                guard let action = row["actionKey"]?.stringValue,
                      row["resultDigest"] == .string(LocalImport.digest(Data(preview.utf8))),
                      try proof(call: call, key: action, page: page, audit: audit, pin: pin,
                                operations: operations, binding: key).bound else {
                    frame.blocked = "unknownJoin"
                    continue
                }
                // For validation only. Send the original provider body.
                remaining = remaining.replacingOccurrences(of: preview, with: "", options: .literal)
            }
            if excerpts.contains(where: { $0.utf8.elementsEqual(preview.utf8) || $0.contains(preview) }) {
                frame.exactExcerpts.append(receipt)
            }
            if occurrences[preview]?.count == 1 && references.contains(where: { $0.utf8.elementsEqual(preview.utf8) }) {
                frame.references.append(receipt)
            }
        }
        if remaining.contains(#""join":"#) { frame.blocked = "unverifiedJoin" }
        audit.entries[index] = frame
        if frame.blocked != nil { throw SubagentAPI.Failure.unexpectedWire }
    }

    private final class Capture: Sendable {
        let data = Mutex(Audit())
        func observe(_ runtime: AgentRuntime, trial: ListTrial, task: UUID,
                     operations: [ComponentContextRead]) async -> WorkStatus {
            await ModelGateway.$observeAPI.withValue({ id, input, limit, text in
                self.data.withLock {
                    $0.observe(id, input: input, limit: limit, output: text, predicate: trial.question, operations: operations)
                }
            }) {
                await ListReadProbe.$observe.withValue({ id, event in
                    if id == task { self.data.withLock { $0.event(event) } }
                }) {
                    await ListReadProbe.$observeReceipt.withValue({ receipt, row in
                        guard row["task"]?.uuid == task else { return }
                        self.data.withLock { audit in
                            guard let call = ModelGateway.currentCallID else { audit.irregular = true; return }
                            audit.rows.append((call, receipt, row))
                        }
                    }) {
                        await runtime.run()
                    }
                }
            }
        }
    }

    // Recompute the exact host key using only the original signed offer and
    // original strict proposal. This verification never invokes a tool.
    private typealias Proof = (bound: Bool, predicate: String?, input: CJ?, column: String?)

    private func parentRows(_ page: CJ) -> [[Int]]? {
        guard let entries = page["parentRows"]?.arrayValue, !entries.isEmpty else { return nil }
        var rows = [[Int]]()
        for entry in entries {
            guard let pair = entry.arrayValue, pair.count == 2,
                  let branch = pair[0].intValue, branch > 0, let offset = pair[1].intValue, offset >= 0
            else { return nil }
            rows.append([branch, offset])
        }
        return Set(rows).count == rows.count ? rows : nil
    }

    private func proof(call: UUID, key: String, page: CJ, audit: Audit, pin: ContextRequest,
                       operations: [ComponentContextRead], binding: UUID) throws -> Proof {
        let unknown: Proof = (false, nil, nil, nil)
        guard let output = audit.decisions[call], let names = audit.handles[call],
              let action = operations.first(where: { $0.binding.id == binding }) else { return unknown }
        func predicate(_ input: CJ?) -> String? {
            let terms = input?["where"]?.arrayValue
            let pairs = input?["filter"]?.objectValue
            if input?["ids"] != nil { return "ids" }
            guard (terms?.count ?? 0) + (pairs?.count ?? 0) == 1 else { return nil }
            let field = pairs?.keys.first ?? terms?.first?["field"]?.stringValue
            let value = pairs?.values.first ?? terms?.first?["value"]
            if let terms, terms.first?["op"] != .string("eq") { return "other" }
            if field == "status" && value == .string("open") { return "openStatus" }
            if field == "title", let key = value?.stringValue {
                if key == "AbsentA" || key == "AbsentB" { return key }
                if Self.titles.contains(key) { return "exactTitle" }
            }
            return "other"
        }
        if let step = page["step"]?.intValue, let branch = page["branch"]?.intValue,
           step > 0, branch > 0, let object = try CompositeRead.envelope(output) {
            let plan = try CompositeRead(object, local: false, paging: pin.permitsListPaging,
                                         sequence: pin.steering.sequence) { name in
                operations.first { $0.binding.id == names[name] }
            }
            guard plan.steps.indices.contains(step - 1), plan.steps[step - 1].action.binding.id == binding else {
                return unknown
            }
            let item = plan.steps[step - 1]
            let clause = step == 1 ? predicate(item.input) : (item.match == "title" ? "matchTitle" : "other")
            let lookup = audit.entries.prefix { $0.id != call }.count + 1
            let initial = try plan.key(step: 0, index: 0)
            let repeated = plan.recheck && audit.rows.prefix(while: { $0.0 != call }).contains {
                $0.2["actionKey"] == .string(initial)
            }
            let repeatID = repeated ? (pin.attemptID?.uuidString ?? "") + "/" + String(lookup) : ""
            let expected = try plan.key(step: step - 1, index: branch - 1, repeatID: repeatID)
            let join = try OperationGateway.operationID(TaskBasis.fingerprint([pin.taskID.uuidString, initial, repeatID]))
            guard expected == key, page["join"] == .id(join),
                  page["intermediate"] == .bool(step < plan.steps.count),
                  page["offset"]?.intValue == (item.input["offset"]?.intValue ?? 0),
                  (step == 1 ? (branch == 1 && page["parentRows"] == nil) : parentRows(page) != nil) else {
                return unknown
            }
            return (true, clause, item.input, item.column)
        }
        guard page["step"] == nil, page["branch"] == nil, page["join"] == nil, page["parentRows"] == nil
        else { return unknown }
        if let proposals = try? Lookup.parse(output) {
            for proposal in proposals where proposal.op == .read_operation &&
                names[proposal.handle ?? ""] == binding {
                if let input = proposal.input, try proposal.key(for: action.location) == key,
                   audit.selectors[call]?.contains(where: { $0.0 == action.location && $0.1 == input }) == true {
                    let checked = try RecordRestriction(action, input: input, column: proposal.column, local: false,
                                                        permitsPaging: pin.permitsListPaging)
                    return (true, predicate(input), input, checked.field)
                }
            }
        }
        return unknown
    }

    // Parent coordinates refer to filtered pages, not the original rows.
    // The intermediate receipt omits all values. Reconstruct only complete
    // exact predicates from this fixture's frozen authorized data.
    private func positions(_ proof: Proof, table: Table, call: UUID, page: CJ, prior: [Receipt],
                           records: [CJ], tasks: [CJ]) -> Positions? {
        guard proof.bound, let input = proof.input, let field = proof.column,
              (input["offset"]?.intValue ?? 0) == 0, page["partial"] == .bool(false),
              let limit = input["limit"]?.intValue else { return nil }
        let step = page["step"]?.intValue, branch = page["branch"]?.intValue
        var rows: [Int]
        var taskRows = [Int]()
        if table == .tasks {
            guard step == nil || (step == 1 && branch == 1) else { return nil }
            switch proof.predicate {
            case "openStatus":
                guard field == "title" else { return nil }
                rows = records.indices.filter { records[$0]["status"] == .string("open") }
                if let sort = input["sort"] {
                    guard sort == .string("title") else { return nil }
                    rows.sort { (records[$0]["title"]?.text ?? "") < (records[$1]["title"]?.text ?? "") }
                    if input["descending"] == .bool(true) { rows.reverse() }
                }
            case "AbsentA", "AbsentB":
                guard let name = proof.predicate else { return nil }
                rows = records.indices.filter { records[$0]["title"] == .string(name) }
            default: return nil
            }
        } else {
            guard field == "body", let source = prior.last(where: {
                $0.table == "tasks" && $0.predicate == "openStatus" && $0.scopeValid
            }), let origins = source.positionProof?.rows else { return nil }
            guard origins.allSatisfy({ tasks.indices.contains($0 - 1) }) else { return nil }
            let keys = origins.compactMap { tasks[$0 - 1]["title"]?.stringValue }
            guard keys.count == origins.count else { return nil }
            let title: String
            if step == 2, let branch, proof.predicate == "matchTitle" {
                guard source.intermediate, source.callID == call, source.step == 1,
                      let join = source.join, page["join"] == .id(join), let parent = source.branch,
                      let start = source.offset, let pairs = parentRows(page),
                      input["ids"] == nil, (input["filter"]?.objectValue ?? [:]).isEmpty,
                      (input["where"]?.arrayValue ?? []).isEmpty else { return nil }
                var seen = Set<String>()
                let distinct = keys.filter { seen.insert($0).inserted }
                guard distinct.indices.contains(branch - 1) else { return nil }
                title = distinct[branch - 1]
                let linked = keys.indices.filter { keys[$0] == title }
                // Check every contributing parent, including duplicate keys.
                guard pairs == linked.map({ [parent, start + $0] }) else { return nil }
                taskRows = linked.map { origins[$0] }
            } else {
                guard step == nil, proof.predicate == "exactTitle", !source.intermediate,
                      let name = input["filter"]?["title"]?.stringValue ?? input["where"]?.arrayValue?.first?["value"]?.stringValue,
                      keys.contains(name) else { return nil }
                title = name
                taskRows = keys.indices.filter { keys[$0] == title }.map { origins[$0] }
            }
            rows = records.indices.filter { records[$0]["title"] == .string(title) }
            guard rows.count == 1 else { return nil }
        }
        guard rows.count == page["total"]?.intValue, rows.count <= limit else { return nil }
        if page["intermediate"] == .bool(true) {
            guard table == .tasks, rows.count == page["count"]?.intValue else { return nil }
        } else {
            guard let items = page["items"]?.arrayValue, items.count == rows.count else { return nil }
            for (item, row) in zip(items, rows) {
                guard let expected = records[row][field], item == .object([field: expected]) else { return nil }
            }
        }
        let basis = step == nil ? "acceptedSelectorAndReceipt"
            : (step == 1 ? "snapshotAndIntermediateReceipt" : "snapshotAndParentRows")
        return .init(basis: basis, rows: rows.map { $0 + 1 }, taskRows: taskRows)
    }

    private func receipt(_ item: (UUID, UUID, CJ), audit: Audit, pin: ContextRequest,
                         operations: [ComponentContextRead], start: ServerState, end: ServerState,
                         prior: [Receipt], tasks: [CJ]) throws -> Receipt {
        let (call, receipt, row) = item
        let key = try #require(row["actionKey"]?.stringValue)
        let expected = try OperationGateway.operationID(TaskBasis.fingerprint([pin.taskID.uuidString, key, "preview"]))
        let record = try #require(end.context.calls[call])
        try #require(record.purpose == .lookup && record.taskID == pin.taskID && record.receivedAt != nil)
        try #require(expected == receipt && row["source"] == .string("agent") && row["status"] == .string("excerpt"))
        let binding = try #require(row["binding"]?.uuid)
        let action = try #require(operations.first { $0.binding.id == binding })
        let table = try #require(Table(rawValue: action.binding.entry))
        let datasetID = try #require(action.storageDataset)
        let data = try #require(start.components.datasets[datasetID])
        try #require(row["previewDataset"]?.uuid == datasetID && row["previewRevision"]?.intValue == data.revision)
        let preview = try #require(row["preview"]?.stringValue)
        let digest = LocalImport.digest(Data(preview.utf8))
        try #require(row["resultDigest"] == .string(digest))
        let doc = try ComponentJSONDocument.decode(Data(preview.utf8), path: "receipt")
        try #require(doc["revision"]?.intValue == data.revision)
        let total = try #require(doc["total"]?.intValue)
        let partial = try #require(doc["partial"]?.boolValue as Bool?)
        let intermediate = doc["intermediate"] == .bool(true)
        try #require((doc["items"] == nil) == intermediate)
        let items = doc["items"]?.arrayValue ?? []
        let visible = allowed(preview) && validProjection(doc, table: table)
        let cells = visible ? items : []
        let fields = Set(cells.flatMap { Array(($0.objectValue ?? [:]).keys) })
        let actual = try #require(data.records[table.rawValue])
        let position = "operation/list/\(data.revision)/\(digest)"
        let trace = end.context.traces[pin.taskID]?.sources.contains {
            $0.location.id == binding && $0.location.position == position && $0.location.version == action.binding.version
        } ?? false
        let replies = audit.entries.filter {
            $0.blocked == nil && $0.references.contains(receipt) && end.context.calls[$0.id]?.purpose == .reply &&
                end.context.calls[$0.id]?.receivedAt != nil
        }.map(\.id)
        let bound = try proof(call: call, key: key, page: doc, audit: audit, pin: pin,
                              operations: operations, binding: binding)
        let proof = visible ? positions(bound, table: table, call: call, page: doc, prior: prior,
                                        records: actual, tasks: tasks) : nil
        let matches = intermediate ? [] : (proof?.rows ?? []).map { [$0] }
        return .init(id: receipt, callID: call, table: table.rawValue, bindingVersion: action.binding.version,
            revision: data.revision, join: bound.bound ? doc["join"]?.uuid : nil, parentRows: parentRows(doc),
            step: doc["step"]?.intValue, branch: doc["branch"]?.intValue,
            offset: (doc["offset"] ?? doc["applied"]?["offset"])?.intValue, total: total,
            count: doc["count"]?.intValue ?? items.count, partial: partial, intermediate: intermediate,
            fields: fields.sorted(), matchingRows: matches, positionProof: proof,
            predicate: bound.predicate, proposalBound: bound.bound,
            scopeValid: visible, trace: trace, replyCalls: replies)
    }

    private func projection(_ end: ServerState, pin: ContextRequest, status: WorkStatus,
                            device: UUID, calls: [UUID]) throws -> Projection {
        let chatID = pin.scope.chatID
        let transmitted = ChatProjection.$enabled.withValue(true) {
            ChatProjection.$turnEnabled.withValue(true) { end.chatState(for: device) }
        }
        let bytes = try AppJSON.encoder().encode(transmitted)
        let decoder = AppJSON.decoder()
        decoder.userInfo[.negotiatedChatTurn] = true
        let view = try decoder.decode(AppState.self, from: bytes)
        let chat = try #require(view.chats.first { $0.id == chatID })
        let summary = try #require(view.tasks.first { $0.id == pin.taskID })
        try #require(summary.chatID == chatID && summary.status == status)
        let user = try #require(chat.messages.first { $0.id == pin.origin })
        try #require(user.role == .user && user.text.utf8.elementsEqual(question.utf8))
        let message = chat.messages.last { $0.role == .assistant }
        var clean = allowed(String(decoding: bytes, as: UTF8.self))
        var records = [UUID](), pages = 0, gaps = 0
        if status == .completed {
            let identity = try #require(message?.turnIdentity)
            try #require(identity == pin.turnIdentity && identity.taskID == pin.taskID)
            records = try end.contextDocumentCalls(for: pin.taskID, device: device)
            try #require(records == calls)
            for call in records {
                let query = FrameInspectionQuery(task: pin.taskID, call: call)
                var page = try end.contextPage(chatID: chatID, device: device, query: query)
                let revision = page.revision
                let count = page.pageCount
                for n in 0..<count {
                    if n > 0 {
                        let query = FrameInspectionQuery(task: pin.taskID, call: call, revision: revision, page: n)
                        page = try end.contextPage(chatID: chatID, device: device, query: query)
                    }
                    let data = try AppJSON.encoder().encode(page)
                    let result = try AppJSON.decoder().decode(InspectedContextFrame.self, from: data)
                    try #require(result.callID == call && result.revision == revision && result.page == n)
                    try #require(result.originID == pin.origin && result.modelID == pin.modelID)
                    clean = clean && allowed(String(decoding: data, as: UTF8.self))
                    pages += 1
                    gaps += result.sections.filter { $0.state == .unavailable }.count
                }
            }
        }
        let wire = transmitted.chats.first { $0.id == chatID }?.messages.last { $0.role == .assistant }
        let viewState = AstraComparison.Delivery.View(wire: wire, decoded: message, task: pin.taskID)
        return .init(answer: clean ? message?.text : nil, delivery: clean ? viewState : nil,
                     documents: records, pages: pages, gaps: gaps, clean: clean)
    }

    // A correct visible answer and the specific test route are independent
    // observations. In particular an optional join is not a sequential read.
    private func routeMatches(_ receipts: [Receipt], frames: [Frame]) -> Bool {
        guard receipts.allSatisfy({ $0.positionProof != nil && $0.proposalBound && $0.scopeValid && !$0.partial }),
              frames.allSatisfy({ frame in
                  frame.gatewayEntries == frame.gatewayReturns &&
                  frame.gatewayReturns == receipts.filter { $0.callID == frame.id }.count
              }) else { return false }
        let warmup = variant == "retry" ? 2 : 0
        guard receipts.count == warmup + 3 else { return false }
        if warmup > 0 {
            let misses = receipts.prefix(warmup)
            guard misses.compactMap(\.predicate) == ["AbsentA", "AbsentB"],
                  misses.allSatisfy({ $0.table == "tasks" && $0.total == 0 && $0.count == 0 }),
                  Set(receipts.prefix(3).map(\.callID)).count == 3 else { return false }
        }
        let source = receipts[warmup]
        let targets = receipts.suffix(2)
        guard source.table == "tasks", source.predicate == "openStatus", source.count == 2, source.total == 2,
              targets.allSatisfy({ $0.table == "notes" && $0.fields == ["body"] && $0.count == 1 && $0.total == 1 }),
              Set(targets.compactMap { $0.positionProof?.taskRow }) == [1, 3],
              Set(targets.flatMap(\.matchingRows).flatMap { $0 }) == [1, 102] else { return false }
        if variant == "joined" {
            return source.intermediate && source.fields.isEmpty && source.step == 1 && source.join != nil &&
                source.parentRows == nil && targets.allSatisfy {
                    $0.callID == source.callID && $0.step == 2 && $0.predicate == "matchTitle" &&
                    $0.join == source.join && $0.parentRows != nil
                } &&
                targets.compactMap(\.branch) == [1, 2] &&
                !frames.contains(where: \.intermediateValues)
        }
        return !source.intermediate && source.fields == ["title"] && Set(source.matchingRows.flatMap { $0 }) == [1, 3] &&
            targets.allSatisfy { $0.callID != source.callID && $0.predicate == "exactTitle" } &&
            frames.contains { $0.intermediateValues && $0.exactExcerpts.contains(source.id) }
    }

    func run(_ f: Fixture, root: URL) async throws -> Result {
        let store = f.service.store
        let (sources, excluded, excludedDataset) = try await install(f)
        let connection = try await SubagentAPI.connection(f)
        let enabled = try await f.service.enableCloudConnection(connection, deviceID: f.owner)
        let model = try #require(enabled.chatModels.first { $0.connectionID == connection })
        try #require(model.kind == .openAI && model.model == SubagentAPI.model)
        let route = try #require(ChatModelRoute(model, in: enabled))
        let message = NewMessage(text: question, modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: nil, expectedRoute: route, requestID: UUID())
        let start = ContinuousClock.now
        _ = try await f.service.message(in: f.chat.id, input: message, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let task = claim.run.id
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[task])
        try pin.validateFormat()
        try #require(pin.deviceID == f.peer && pin.modelID == model.id && pin.origin == claim.origin)
        try #require(claim.chatID == f.chat.id && pin.attemptID == claim.owner.attemptID && claim.reviewModelID == nil)
        try #require(pin.connectionID == connection && pin.credentialRevision == route.credentialRevision)
        try #require(pin.selection == nil && pin.permitsDefaultTools && pin.basis?.approvedCloud == true)
        try #require(pin.permitsContinuedPlanning && pin.recordsDocument && !pin.permitsSubagents)
        let admitted = try Flagship.admittedLists(sources, claim: claim, in: state, registry: f.registry)
        let tables = admitted.values.map(\.rawValue).sorted()
        try #require(tables == ["notes", "tasks"] && admitted[excluded] == nil)
        let (_, catalog) = try OperationGateway(registry: f.registry).runCatalog(for: pin, in: state,
                                                                                local: false, checking: nil)
        let ops = catalog.operations
        try #require(ops.count == 2 && ops.allSatisfy { $0.id == "list" && CompositeRead.eligible($0) })
        try #require(ops.allSatisfy { admitted[$0.binding.id] != nil && $0.storageDataset != excludedDataset })
        let hidden = sources.flatMap { [$0.connector, $0.dataset, $0.skill] } + [excluded, excludedDataset, connection]
        let capture = Capture()
        let client = ModelClient(exchange: { request in
            guard let id = ModelGateway.currentCallID, let row = await store.snapshot().context.calls[id],
                  row.taskID == task, row.attemptID == claim.owner.attemptID, row.modelID == model.id,
                  row.dispatchedAt != nil, row.receivedAt == nil, row.subagent == nil,
                  row.purpose == .lookup || row.purpose == .reply else { throw SubagentAPI.Failure.unexpectedWire }
            try capture.data.withLock {
                try checkWire(request, id: id, audit: &$0, hidden: hidden, tables: admitted,
                              pin: pin, operations: ops)
            }
            let payload = try await AstraContextProbe.exchange(request, root: root)
            capture.data.withLock { state in
                if let i = state.entries.firstIndex(where: { $0.id == id }) {
                    state.entries[i].responseBytes = payload.body.count
                }
            }
            return payload
        }, exchangeLines: { _, _ in throw SubagentAPI.Failure.unexpectedWire })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: f.registry,
                                   useLoop: true, web: NoExecution(), terminal: NoExecution())
        let status = await capture.observe(runtime, trial: self, task: task, operations: ops)
        let elapsed = Int((start.duration(to: .now) / .milliseconds(1)).rounded())
        let end = await store.snapshot()
        let progress = try await f.service.taskProgress(task, after: 0, deviceID: f.peer)
        let assistants = progress.summary?.subagents ?? []
        try #require(assistants.isEmpty)
        let audit = capture.data.withLock { $0 }
        let ledger = end.context.calls.filter { $0.value.taskID == task && $0.value.dispatchedAt != nil }
        let ids = audit.entries.map(\.id).filter { ledger[$0] != nil }
        try #require(!audit.irregular && ids.count == ledger.count && Set(ids) == Set(ledger.keys))
        let calls = try ids.map { id -> Call in
            let row = try #require(ledger[id])
            try #require(row.attemptID == claim.owner.attemptID && row.modelID == model.id && row.subagent == nil)
            return .init(id: id, purpose: row.purpose.rawValue, received: row.receivedAt != nil,
                input: row.inputTokens, output: row.outputTokens, networkBytes: row.networkBytes,
                inputLimit: ContextBudget(model: model, purpose: row.purpose).limit,
                dispatchedAt: row.dispatchedAt, receivedAt: row.receivedAt, usage: row.providerUsage)
        }
        let tasks = try #require(state.components.datasets[sources[0].dataset]?.records["tasks"])
        var receipts = [Receipt]()
        for row in audit.rows {
            let verified = try receipt(row, audit: audit, pin: pin, operations: ops, start: state, end: end,
                                       prior: receipts, tasks: tasks)
            receipts.append(verified)
        }
        for id in sources.map(\.dataset) + [excludedDataset] {
            let before = try #require(state.components.datasets[id])
            let after = try #require(end.components.datasets[id])
            try #require(before.revision == after.revision && before.records == after.records)
        }
        let owner = try projection(end, pin: pin, status: status, device: f.owner, calls: ids)
        let peer = try projection(end, pin: pin, status: status, device: f.peer, calls: ids)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let sameDelivery = try encoder.encode(owner) == encoder.encode(peer)
        try #require(sameDelivery)
        let after = await store.snapshot()
        try #require(after.context.calls.count == end.context.calls.count && after.app.metrics.requests == end.app.metrics.requests)
        let clean = receipts.allSatisfy(\.scopeValid) && owner.clean && peer.clean &&
            audit.entries.allSatisfy { $0.blocked == nil && $0.questionExact && $0.bodyDigest != nil }
        let lines = (owner.displayedAnswer ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let exact = status == .completed && lines.sorted() == Self.bodies.sorted()
        let bodyRows = receipts.filter { $0.table == "notes" && $0.fields == ["body"] && !$0.partial }
        let both = ids.contains { call in
            let visible = bodyRows.filter { $0.replyCalls.contains(call) }
            return visible.contains { $0.positionProof?.taskRow == 1 && $0.positionProof?.rows == [1] }
                && visible.contains { $0.positionProof?.taskRow == 3 && $0.positionProof?.rows == [102] }
        }
        return .init(variant: variant, question: question, model: model.model, taskID: task,
            attemptID: claim.owner.attemptID, originID: pin.origin, window: model.contextLength,
            cloudApproved: pin.basis?.approvedCloud == true, defaultTools: pin.permitsDefaultTools, listAccess: tables,
            otherBindingExcluded: admitted[excluded] == nil, status: status, elapsedMS: elapsed,
            frames: audit.entries, calls: calls, receipts: receipts, owner: owner, peer: peer,
            progress: progress.events.map { $0.phase.rawValue + ($0.reason.map { "/" + $0.rawValue } ?? "") },
            answer: owner.answer, displayedAnswer: owner.displayedAnswer,
            exactAnswer: exact, matchedPath: routeMatches(receipts, frames: audit.entries),
            bothBodiesInReply: both, clean: clean)
    }
}
#endif
