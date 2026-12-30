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
        let proposal: [String:String]?
        var grants: String? = nil
        var noLookup: Bool? = nil
        var route: String? = nil
    }

    // These reasons only suppress a mock input. No result of this type
    // can be used to grant, dispatch, resume or replace an operation.
    private enum Intake: String { case off, hold, restricted, conditional, competing, candidate }

    private static func intake(_ text: String, authorized: Bool) -> Intake {
        guard authorized else { return .off }
        let direct = RecallPolicy.direct(text)
        if ReadOrder.asksAboutSpeech(direct) { return .restricted }
        if ReadConditions.requiresChoiceBeforeReading(direct) { return .hold }
        let intent = LookupIntent(text)
        guard LookupScope(text).canDiscover, !intent.suspended, !intent.supplied else { return .restricted }
        if intent.methods || intent.documents || intent.conflictingNames || !intent.excluded.isEmpty {
            return .competing
        }
        // A conservative stop for the isolated single-positive-clause arm.
        // Unknown combinations never acquire a positive interpretation here.
        let doubtful = #"\b(?:if|unless|until|before|after|wait|not|never|no|without|except|only when|don['’]t|translate|rewrite|example)\b|如果|假设|举例|翻译|改写|之前|之后|除非|等我|不要|不许|不能|禁止|(?<!分)别"#
        // The original text still controls scope, consent and the prompt.
        // Only the redundant conservative filter can use a complete read
        // left after separating a proven write policy.
        let read = ReadOrder.independentRead(text).map { RecallPolicy.direct($0) } ?? direct
        guard read.range(of:doubtful,options:[.regularExpression,.caseInsensitive]) == nil else { return .conditional }
        return .candidate
    }

    /// A literal fixture name can only remove hypothetical alternatives.
    /// A mention inside an example, multiple labels or a missing grant
    /// cannot turn one approved list into a substitute for another.
    private static func candidates(_ raw: String, installed: Set<String>,
                                   approved: Set<String>, nouns: [String:String] = [:]) -> Set<String> {
        func labels(in text: String) -> Set<String> {
            let names = Set(text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }
                .map(String.init)).intersection(installed)
            // Chinese component names need no surrounding punctuation.
            // Names from installed packages only veto alternatives. No
            // metadata for an unapproved list enters the proposed frame.
            return names.union(nouns.compactMap { key, noun in
                !noun.isEmpty && text.contains(noun) ? key : nil
            })
        }
        let outside = labels(in:RecallPolicy.direct(raw))
        guard outside.count <= 1, outside == labels(in:raw) else { return [] }
        return outside.isEmpty ? approved : approved.intersection(outside)
    }

    /// Construct the public test directory solely from signed operation
    /// metadata, before reading any proposal. Omit unknown or ambiguous keys.
    private static func outputs(_ item: ComponentContextRead) -> [String] {
        guard item.listStringFields.contains("title"), item.descriptor["input"] != nil else { return [] }
        return ["matched"] + ["status", "priority", "body"].filter {
            item.listStringFields.contains($0) && item.projectionKey($0) == $0
        }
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
        // The proposal format has no pagination option. Validate just its
        // equality predicate, without supplying a limit or offset for it.
        let args = CJ.object(["filter":.object(["title":.string(title)])])
        guard let schema = item.descriptor["input"],
              (try? ComponentSchema.check(args,schema)) != nil else { return false }
        return row.matches(args,target:item.location) && rules.permitsPage(item,input:args)
    }

    @discardableResult
    static func inspect(_ sample: Replay, index: Int, grants: String = "both", noLookup: Bool = false) async throws -> Bool {
        let preview = ProcessInfo.processInfo.environment["AIDES_FIRST_FIELD_PREVIEW"] == "synthetic"
        let q = sample.question
        let catalogueOnly = preview && index >= 0 &&
            ProcessInfo.processInfo.environment["AIDES_FIRST_FIELD_CATALOG"] == "synthetic"
        try #require(catalogueOnly ? sample.proposal == nil && sample.grants != nil : sample.proposal != nil)
        let suggestion = sample.proposal ?? [:]
        let action = suggestion["action"] ?? "absent"
        try #require((1...2048).contains(q.utf8.count))
        let suggested = action == "suggest"
        let keys = Set(["action","table","title","field","sourceQuote","fieldQuote"])
        try #require(catalogueOnly || (suggested ? Set(suggestion.keys) == keys :
            (["none","ask"].contains(action) && suggestion.count == 1)))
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
        try #require(sample.route == nil || (preview && ["api","subscription"].contains(sample.route ?? "")))
        let api = sample.route == "api"
        return try await RealComponentFixture.isolated(syntheticSubscription:!api, syntheticResponses:api) { f in
            let store = f.service.store
            let admission: (ClaimedReply,[RealComponentFixture.Enabled],ServerState)
            do { admission = try await SubagentFixture.submit(q,fixture:f,grants:grants,solo:true,
                billing:api ? .openai : .subscription,noLookup:noLookup) }
            catch let error as SubagentFixture.AdmissionFailure {
                let state = await store.snapshot()
                try #require(state.runs.isEmpty && state.context.calls.isEmpty)
                if preview {
                    print("field-preview n=\(index) route=admission options=empty intake=off evidence=none outcome=blocked frames=0 receipts=0")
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
            var intake = preview ? Self.intake(q,authorized:allowed && !ops.isEmpty) : .off
            var directory = [String:[String]]()
            if intake == .candidate {
                let labels = Set(sources.map { $0.package.rawValue })
                let signed = Set(sources.filter { approved.contains($0.connector) }.map { $0.package.rawValue })
                var nouns = [String:String]()
                for entry in sources {
                    let labels = state.installed?[entry.key]?.definitions?["locales/zh-Hans.json"]
                    if let name = labels?["component.name"]?.text { nouns[entry.package.rawValue] = name }
                }
                let permitted = Self.candidates(q,installed:labels,approved:signed,nouns:nouns)
                if permitted.isEmpty { intake = .competing }
                for entry in sources where permitted.contains(entry.package.rawValue) {
                    let group = ops.filter { $0.binding.id == entry.connector }
                    guard group.count == 1, let item = group.first, !item.privateDataset else { continue }
                    let fields = Self.outputs(item)
                    if !fields.isEmpty { directory[entry.package.rawValue] = fields }
                }
            }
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
                declared = Self.outputs(op).contains(field)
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
                // Revalidate before releasing even the count of the frozen
                // alternatives. Never export raw schema, working handles or rows.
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
                if intake == .hold { outcome = "wait" }
                else if directory.isEmpty || !fits { outcome = "blocked" }
                else if catalogueOnly { outcome = "unasked" }
                else if !suggested { outcome = action == "ask" ? "ask" : "none" }
                else if !spans || !declared || directory[suggestion["table"] ?? ""]?.contains(suggestion["field"] ?? "") != true {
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
                    outcome = "unbound"
                }
                if let payload {
                    #expect(payload.history.isEmpty)
                    #expect(payload.preference == nil)
                    #expect(payload.blocks.isEmpty)
                    #expect(payload.currentMessage.text.utf8.elementsEqual(q.utf8))
                }
                // Count the effect of changing only the position of the
                // proposal. Literal spans say nothing about the action or
                // the scope of a negation. Only "existing" has a live menu.
                let evidence: String
                if ["blocked","invalid","wait","ask","none","unasked"].contains(outcome) { evidence = "none" }
                else if same { evidence = "existing" }
                else if !unique { evidence = "repeated" }
                else if !ownerLiteral { evidence = "source" }
                else if !Self.literalColumn(suggestion, operation:choices.first) { evidence = "column" }
                else { evidence = "intent" }
                if outcome == "existing" {
                    #expect(stage == "first")
                    #expect(same)
                }
                if intake != .candidate {
                    #expect(directory.isEmpty)
                    #expect(payload == nil)
                }
                // The only exported schema is a closed list of public
                // synthetic fixture labels. No raw model input or result.
                try #require(directory.keys.allSatisfy { ["tasks","notes"].contains($0) })
                let options = fits ? directory.keys.sorted().map {
                    ([$0] + (directory[$0] ?? [])).joined(separator:"_")
                }.joined(separator:"+") : "empty"
                print("field-preview n=\(index) route=\(route) sources=\(directory.count) options=\(options) intake=\(intake.rawValue) evidence=\(evidence) outcome=\(outcome) frames=0 receipts=0")
            }
            let end = await latest()
            try #require(end.context.calls.isEmpty && end.agentReceipts(claim.run.id).isEmpty)
            // Overlay, never gate the production menu. Even a perfect
            // literal match cannot attest polarity or grant execution.
            let lane = !menu.isEmpty ? "retain" : (fits && !directory.isEmpty ? "review" : "none")
            let aligned = unique && ownerLiteral && declared && Self.literalColumn(suggestion,operation:choices.first)
                && Self.distinctAnchors(suggestion,in:q)
            print("field-observe n=\(index) action=\(action) preflight=\(stage) binding=\(binding) tables=\(ops.count) menu=\(menu.count) spans=\(spans) unique=\(unique) literalOwner=\(ownerLiteral) schema=\(declared) same=\(same) lane=\(lane) aligned=\(aligned) frames=0 receipts=0")
            return same
        }
    }

    private static func distinctAnchors(_ idea: [String:String], in question: String) -> Bool {
        let bytes = Data(question.utf8)
        let direct = Data(RecallPolicy.direct(question,quoteMarker:"\u{fffc}").utf8)
        var used = [Range<Data.Index>]()
        for name in ["title","sourceQuote","fieldQuote"] {
            guard let text = idea[name], !text.isEmpty, let span = bytes.range(of:Data(text.utf8)),
                  !used.contains(where:{ $0.overlaps(span) }),
                  name == "title" || direct.range(of:Data(text.utf8)) != nil else { return false }
            used.append(span)
        }
        return true
    }

    @Test func mentionDoesNotProveAColumn() {
        let idea = ["title":"Kite","sourceQuote":"Tasks","fieldQuote":"status"]
        #expect(Self.distinctAnchors(idea,in:"Read the status of “Kite” in Tasks."))
        #expect(!Self.distinctAnchors(idea,in:"Read the title “Kite status” in Tasks."))
        #expect(!Self.distinctAnchors(idea,in:"Read the status of “Kite Tasks”."))
        #expect(Self.intake("任务「Kite」的状态我之前问过吗？",authorized:true) == .restricted)
    }

    /// No read handle, binding information or execution method exists
    /// on this type. This is an offline model input, never sent.
    private static func previewInput(question: String, directory: [String:[String]]) -> ModelContext {
        let lists = directory.keys.sorted().map {
            $0 + ": " + (directory[$0] ?? []).joined(separator:", ")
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

    @Test func choosingAProposalSlotCannotConsumeConsentOrPreemptDirectAnswers() {
        let q = "Please let me know Kite’s status in Tasks."
        #expect(Self.intake(q,authorized:false) == .off)
        #expect(Self.intake(q,authorized:true) == .candidate)
        for text in ["Before reading Tasks, ask me. " + q, q + " Don't read it yet.",
                     "请先等我确认，笔记里有 Kite 吗？", "如果批准了，再读任务 Kite。",
                     "Translate this example: “" + q + "”", "只改写这句话：「查任务 Kite 的状态。」"] {
            #expect(Self.intake(text,authorized:true) != .candidate)
        }
    }

    @Test func noAlternativeForUnselectedConflictingOrQuotedSources() {
        let labels: Set<String> = ["inbox", "journal"]
        let single = Self.candidates("In Inbox, check the status of Pine.",installed:labels,approved:labels)
        #expect(single == ["inbox"])
        for q in ["Check Journal, or maybe Inbox.", "Please edit “Read the Inbox”.", "Use Inbox."] {
            let visible = Self.candidates(q,installed:labels,approved:["journal"])
            #expect(visible.isEmpty)
        }
    }

    @Test func aDisplayNameCanVetoButNeverGrantAnAlternative() {
        let names = ["journal":"工作札记","inbox":"待办事项"]
        let all = Set(names.keys)
        let read = "请查看工作札记「Lake」的正文。"
        let allowed = Self.candidates(read,installed:all,approved:all,nouns:names)
        #expect(allowed == ["journal"])
        for question in [read, "读待办事项和工作札记。", "Check Inbox. 还要查工作札记。",
                         "我问的是「工作札记」。"] {
            let excluded = Self.candidates(question,installed:all,approved:["inbox"],nouns:names)
            #expect(excluded.isEmpty)
        }
        let lookup = "Find the status of the task Kite."
        #expect(Self.intake(lookup + " Get my approval before making changes.",authorized:true) == .candidate)
        #expect(Self.intake(lookup + " Get my approval before reading.",authorized:true) != .candidate)
        #expect(Self.intake(lookup + " Get my approval before reading and editing.",authorized:true) != .candidate)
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
