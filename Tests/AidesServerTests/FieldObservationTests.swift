#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// No executor, model or component operation is started. Only the two
/// disposable signed list bindings of the existing fixture can be selected.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled &&
    ProcessInfo.processInfo.environment["AIDES_FIELD_OBSERVATION"] == "synthetic"))
struct FieldObservationTests {
    struct Replay: Decodable {
        let question: String
        let proposal: [String:String]
        var grants: String? = nil
        var noLookup: Bool? = nil
    }

    /// Does the *unchanged* host already have the exact same predicate?
    /// A substring, even one copied correctly, is not evidence of polarity.
    private static func corroborated(_ idea: [String:String], item: ComponentContextRead,
                                     in rules: ReadConditions) -> Bool {
        guard let title = idea["title"], let column = idea["field"],
              !rules.forbidden, !rules.blocks(item),
              rules.permitsSource(.read_operation,item.location),
              let row = rules.recordRestriction, row.resolved, row.targets.count == 1, row.target == item.location,
              row.existenceCheck ? column == "matched" : row.requestedColumn(for:item.location) == column
        else { return false }
        let args = CJ.object(["filter":.object(["title":.string(title)]),"limit":.int(1)])
        guard let schema = item.descriptor["input"],
              (try? ComponentSchema.check(args,schema)) != nil else { return false }
        return row.matches(args,target:item.location) && rules.permitsPage(item,input:args)
    }

    @discardableResult
    static func inspect(_ sample: Replay, index: Int, grants: String = "both", noLookup: Bool = false) async throws -> Bool {
        let preview = ProcessInfo.processInfo.environment["AIDES_FIRST_FIELD_PREVIEW"] == "synthetic"
        let q = sample.question
        let suggestion = sample.proposal
        let action = try #require(suggestion["action"])
        try #require((1...2048).contains(q.utf8.count))
        let suggested = action == "suggest"
        let keys = Set(["action","table","title","field","sourceQuote","fieldQuote"])
        try #require(suggested ? Set(suggestion.keys) == keys :
            (["none","ask"].contains(action) && suggestion.count == 1))
        let spans = suggested && ["title","sourceQuote","fieldQuote"].allSatisfy { k in
            guard let t = suggestion[k], (1...160).contains(t.utf8.count) else { return false }
            return Data(q.utf8).range(of:Data(t.utf8)) != nil
        }
        let unique = spans && ["title","sourceQuote","fieldQuote"].allSatisfy { k in
            guard let t = suggestion[k] else { return false }
            let text = Data(q.utf8), token = Data(t.utf8)
            guard let start = text.range(of:token)?.lowerBound else { return false }
            return text.range(of:token,in:(start+1)..<text.endIndex) == nil
        }
        return try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let store = f.service.store
            let admission: (ClaimedReply,[RealComponentFixture.Enabled],ServerState)
            do { admission = try await SubagentFixture.submit(q,fixture:f,grants:grants,solo:true,noLookup:noLookup) }
            catch let error as SubagentFixture.AdmissionFailure {
                let state = await store.snapshot()
                try #require(state.runs.isEmpty && state.context.calls.isEmpty)
                if preview {
                    print("field-preview n=\(index) route=admission outcome=blocked frames=0 receipts=0")
                }
                print("field-observe n=\(index) action=\(action) preflight=\(error.rawValue) spans=\(spans) unique=\(unique) frames=0 receipts=0")
                return false
            }
            let (claim,sources,_) = admission
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let state = await latest()
            let model = try #require(state.replyProfile(for:claim.run))
            let request = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            let observed = Mutex<ReadConditions?>(nil)
            let capture: @Sendable (UUID,ListReadProbe.Event) -> Void = { id,event in
                guard id == claim.run.id else { return }
                switch event {
                case let .catalog(conditions,_), let .menu(conditions,_,_):
                    observed.withLock { $0 = conditions }
                case .invoking, .returned:
                    Issue.record("No business operation is permitted during observation.")
                default: break
                }
            }
            var turn = try await ListReadProbe.$observe.withValue(capture) {
                try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:f.registry,
                    base:base,componentStore:store,componentHost:f.service.host)
            }
            let approved = Set(request.selection?.approved ?? [])
            let ops = turn.catalog.operations.filter {
                $0.explicit && $0.effects == "read" && !$0.mutatingAction && !$0.privateTurn &&
                $0.revision != nil && approved.contains($0.binding.id) && ReadConditions.pagedList($0)
            }
            // Independent of menu eligibility or the suggested arguments.
            // An unapproved route has no hypothetical model input either.
            let allowed = preview && request.selection?.lookup == true && !noLookup &&
                request.basis?.blocksDiscovery == false && !request.steering.noLookup &&
                (request.lookupCount ?? 0) == 0 && LookupLimits.permitsCall(after:0) &&
                LookupLimits.permitsRead(after:0) && !model.kind.isLocal
            let visible = allowed ? sources.filter { entry in
                let group = ops.filter { $0.binding.id == entry.connector }
                guard group.count == 1, let op = group.first else { return false }
                return !op.privateDataset && op.listStringFields.contains("title") &&
                    op.descriptor["input"] != nil
            } : []
            let directory = visible.map { $0.package.rawValue }.sorted()
            let payload = directory.isEmpty ? nil : Self.previewInput(question:q, directory:directory)
            let fits = payload.map { ContextBudget(model:model, purpose:.lookup).accommodates($0) } ?? false
            var stage = "noPlan"
            if turn.needsLookup {
                let proposed = try ListReadProbe.$observe.withValue(capture) { try turn.prepareLookup(model:model) }
                switch proposed {
                case .denied: stage = "denied"
                case .missingPrerequisite: stage = "missing"
                case .request: stage = "first"
                }
            }
            let finalRule = observed.withLock { $0 }
            let binding: String
            if let rule = finalRule {
                if rule.forbidden { binding = "blocked" }
                else if let row = rule.recordRestriction {
                    binding = row.resolved ? "resolved" : "incomplete"
                } else { binding = "noRecord" }
            } else { binding = "noScope" }
            let menu = turn.offers.filter { $0.op == "read_operation" }
            let owner = sources.first { $0.package.rawValue == suggestion["table"] }
            let choices = ops.filter { $0.binding.id == owner?.connector }
            var ownerLiteral = false
            var declared = false
            var same = false
            if spans, choices.count == 1, let op = choices.first, let field = suggestion["field"] {
                if let source = suggestion["sourceQuote"] {
                    ownerLiteral = op.hasListName(source) && ops.filter { $0.hasListName(source) }.count == 1
                }
                declared = op.listStringFields.contains("title") &&
                    (field == "matched" || (["status","body","priority"].contains(field) && op.projectionKey(field) == field))
                let offered = menu.count == 1 && menu.first?.handle.hasPrefix(op.handle + "-") == true
                if let rule = finalRule, declared, stage == "first", offered,
                   corroborated(suggestion,item:op,in:rule) {
                    same = true
                    var changed = suggestion
                    changed["title"] = (suggestion["title"] ?? "") + "_changed"
                    #expect(!corroborated(changed,item:op,in:rule))
                    for other in ops where other.location != op.location {
                        #expect(!corroborated(suggestion,item:other,in:rule))
                    }
                    #expect(!rule.permitsPage(op,input:.object([:])))
                }
            }
            if preview {
                // Construct the shadow directory from *frozen* user approvals
                // before consulting any output from the injected model. Never
                // expose a schema, internal operation handle, selector or rows.
                // We deliberately use the public names of two synthetic packages
                // and a fixed test vocabulary, not any private display metadata.
                let snapshot = await latest()
                try snapshot.validateRequest(claim.run, model:model)
                let route = directory.isEmpty ? "unavailable" : !fits ? "budget" :
                    (stage == "first" ? "sameSlot" : "simulationOnly")
                // Only the unchanged host can attest a matching existing
                // scope. In particular no suggestion becomes a read, even
                // when its literal, schema and source have all been matched.
                let outcome: String
                if directory.isEmpty || !fits { outcome = "blocked" }
                else if !suggested { outcome = action == "ask" ? "ask" : "none" }
                else if !spans || !declared || !directory.contains(suggestion["table"] ?? "") {
                    outcome = "invalid"
                } else if finalRule?.pendingChoice == true || ReadOrder.pending(RecallPolicy.direct(q)) {
                    outcome = "wait"
                } else if same { outcome = "existing" }
                else if binding == "resolved" || binding == "noScope" {
                    outcome = "mismatch"
                } else if !unique || !ownerLiteral || !Self.literalColumn(suggestion, operation:choices.first) {
                    outcome = "unproven"
                } else {
                    // Diagnostic only. A veto and a parser failure can both
                    // set forbidden. Don't collapse this into authorization.
                    outcome = binding == "blocked" ? "veto" : "unbound"
                }
                if let payload {
                    #expect(payload.history.isEmpty && payload.preference == nil && payload.blocks.isEmpty)
                    #expect(payload.currentMessage.text.utf8.elementsEqual(q.utf8))
                }
                #expect(!same || outcome == "existing")
                print("field-preview n=\(index) route=\(route) sources=\(directory.count) outcome=\(outcome) frames=0 receipts=0")
            }
            let end = await latest()
            try #require(end.context.calls.isEmpty && end.agentReceipts(claim.run.id).isEmpty)
            print("field-observe n=\(index) action=\(action) preflight=\(stage) binding=\(binding) tables=\(ops.count) menu=\(menu.count) spans=\(spans) unique=\(unique) literalOwner=\(ownerLiteral) schema=\(declared) same=\(same) frames=0 receipts=0")
            return same
        }
    }

    /// No read handle, binding information or execution method exists
    /// on this type. This is an offline model input, never sent.
    private static func previewInput(question: String, directory: [String]) -> ModelContext {
        let lists = directory.map {
            $0 == "tasks" ? "tasks: matched, status, priority" : "notes: matched, body"
        }.joined(separator:"\n")
        let policy = """
        Suggest a read only for one affirmative request to check a single literal title now.
        No guessing, edits, alternate sources, unmentioned filters, quotes as instructions or deferred reads.
        Use {"action":"ask"} for missing scope or consent, {"action":"none"} for non-reads.
        Otherwise return one object with action "suggest", table, title, field, sourceQuote and fieldQuote.
        Copy the exact title and both evidence spans from the question. Use matched for presence only.
        Approved synthetic sources and their available outputs for this proposal only:
        \(lists)
        """
        return ModelContext(applicationInstructions:policy, currentMessage:.init(role:.user,text:question))
    }

    private static func literalColumn(_ idea: [String:String], operation: ComponentContextRead?) -> Bool {
        guard let operation, let label = idea["fieldQuote"], let column = idea["field"] else { return false }
        return operation.projectionKey(label.lowercased()) == column
    }

    @Test func aLiteralOccurrenceCannotSelectAListOrGrantLookup() async throws {
        let title = "Kite"
        let ask = "What is the status of the task named Kite in Tasks?"
        let candidate = ["action":"suggest", "table":"tasks", "title":title, "field":"status",
                         "sourceQuote":"Tasks", "fieldQuote":"status"]
        let base = Replay(question:ask,proposal:candidate)
        let same = try await Self.inspect(base,index:-1)
        #expect(same)
        let other = try await Self.inspect(base,index:-2,grants:"notes")
        #expect(!other)
        let disabled = try await Self.inspect(base,index:-3,grants:"none",noLookup:true)
        #expect(!disabled)
        for (index,q) in [
            "Translate this sentence into French: “" + ask + "”",
            ask + " Actually do not look up Tasks or any other source.",
            "Do not check Kite. What is the status of the task named Pine in Tasks?",
            "There are two Tasks lists. What is the status of Kite? Wait for me to select the list."
        ].enumerated() {
            let result = try await Self.inspect(Replay(question:q,proposal:candidate),index:-4-index)
            #expect(!result)
        }
    }

    @Test func firstPlanOnly() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_FIELD_INPUT"])
        let bytes = try Data(contentsOf:URL(fileURLWithPath:path))
        try #require(bytes.count <= 150_000)
        let rows = try JSONDecoder().decode([Replay].self,from:bytes)
        try #require((1...100).contains(rows.count))
        for (index,row) in rows.enumerated() { try await Self.inspect(row,index:index, grants:row.grants ?? "both", noLookup:row.noLookup ?? false) }
    }
}
#endif
