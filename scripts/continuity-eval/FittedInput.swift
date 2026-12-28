// Synthetic cases only. Mirror the role texts passed to the local template.
// Offsets and citation metadata are for the evaluator, never sent as input.
private struct FittedInput: Encodable {
    struct Entry: Encodable {
        let role: String
        let text: String
        var offset: Int?
    }
    struct Source: Encodable {
        let offset: Int?
        let role: String?
        let citation: String
        let label: String
        let kind: String
        let position: String
        let version: Int
        let truncated: Bool?
    }

    // Capture only IDs until a plan has passed validation. The temporary
    // candidates inside plan() cannot be inspected from the test target.
    struct Initial {
        let transcript: [Message]
        let eligible, recent, earlier, prepared, ranked, initial: [UUID]
        let responseLimit: Int
        let stages: Stages
        let observed: [String: Set<UUID>]?

        init(_ turn: TurnSession, policy: DispatchPolicy, state: ServerState, transcript: [Message]) {
            stages = Stages(turn, state: state, plan: policy.plan, transcript: transcript)
            observed = Mirror(reflecting: turn).descendant("debugSelection") as? [String: Set<UUID>]
            self.transcript = transcript
            eligible = Array(turn.history.order.keys)
            recent = turn.history.recent.map(\.id)
            earlier = turn.history.earlier.map(\.id)
            prepared = turn.base.history.compactMap(\.sourceMessageID)
            ranked = turn.items.filter { $0.kind == .history }.map(\.source.id)
            initial = Self.ids(policy.plan)
            responseLimit = policy.outputLimit(for: .reply)
        }

        static func ids(_ plan: ContextPlan) -> [UUID] {
            plan.input.history.compactMap(\.sourceMessageID) +
                plan.trace.sources.filter { $0.kind == .history }.map(\.location.id)
        }
    }

    // Only for synthetic probes. Report positions in the fixture, never real IDs or pin contents.
    struct Stages: Encodable {
        struct Rank: Encodable {
            let offset, score: Int
            let required: Bool
        }
        struct Original: Encodable {
            let offset, terms, score: Int
            let recentTask, dependent: Bool
        }
        let originalMatches: [Original]
        let queryHasIdentifier, queryContinues, queryHistorical, queryChoice: Bool
        let queryBytes, queryTerms: Int
        let deviceAction, attachment, restrictedReply, echo: [Int]
        let derived, blockedHistory, taskTurns, revisionCandidates, revisions, related: [Int]
        let rank: [Rank]
        let priority, lowerPriority, priorityReferences: [Int]?

        init(_ turn: TurnSession, state: ServerState, plan: ContextPlan, transcript: [Message]) {
            let prior = transcript.prefix { $0.id != plan.input.currentMessage.sourceMessageID }
            let index = Dictionary(uniqueKeysWithValues: prior.enumerated().map { ($1.id, $0) })
            func offsets(_ ids: [UUID]) -> [Int] { Set(ids.compactMap { index[$0] }).sorted() }
            let pins = prior.compactMap { state.context.requests[$0.id] }
            deviceAction = offsets(pins.filter { $0.deviceTurn?.action != nil }.map(\.origin))
            attachment = offsets(pins.filter { $0.basis?.attachmentDigest != nil }.map(\.origin))
            restrictedReply = offsets(pins.filter { state.context.traces[$0.taskID]?.restricted == true }.map(\.taskID))
            echo = offsets(pins.filter { $0.echoOrigins != nil }.map(\.taskID))
            let history = turn.history
            derived = offsets(history.localPairs.compactMap { $1.derived ? $0 : nil })
            blockedHistory = offsets(Array(history.restrictedIDs))
            taskTurns = offsets(history.taskTurns.flatMap { $0.map(\.id) })
            revisionCandidates = offsets(history.revisionOriginals.map(\.id))
            revisions = offsets(turn.revisions.map(\.id))
            // Query-side counts only, computed after fitting. Avoid recording
            // any matching terms, translations, or additional message text.
            let ask = plan.input.currentMessage.text
            let topic = HistoryQuery(String(ask.prefix { !"?？".contains($0) }))
            queryBytes = ask.utf8.count
            queryTerms = topic.searchTerms.count
            queryHasIdentifier = topic.hasIdentifier
            queryContinues = TaskContext.continues(ask)
            queryHistorical = TaskContext.historical(ask)
            queryChoice = TaskContext.hasChoice(ask)
            let nearby = Set(history.taskTurns.suffix(TaskContext.nearbyTurns).map { $0[0].id })
            originalMatches = history.revisionOriginals.compactMap { item in
                guard let offset = index[item.id] else { return nil }
                var hits = [String]()
                let score = topic.score(RecallPolicy.direct(item.text), matches: &hits)
                return Original(offset: offset, terms: Set(hits).count, score: score,
                                recentTask: nearby.contains(item.id), dependent: history.localPairs[item.id]?.derived == true)
            }
            related = offsets(turn.relatedOriginals)
            rank = turn.items.compactMap { item in
                guard item.kind == .history, let offset = index[item.source.id] else { return nil }
                return Rank(offset: offset, score: item.score, required: item.required)
            }
            // Keep the optional priority sets out of the production interface. Missing fields
            // on older hosts are omitted rather than interpreted as empty.
            let input = Mirror(reflecting: plan.input)
            priority = (input.descendant("evidenceMessages") as? Set<UUID>).map { offsets(Array($0)) }
            lowerPriority = (input.descendant("lowerPriorityTurns") as? Set<UUID>).map { offsets(Array($0)) }
            priorityReferences = (input.descendant("evidenceCitations") as? Set<String>).map { citations in
                offsets(plan.trace.sources.filter { $0.kind == .history && citations.contains($0.id) }.map(\.location.id))
            }
        }
    }

    struct History: Encodable {
        let count, bytes, recentBytes: Int
        let eligible, recent, earlier, prepared, ranked: [Int]
        let candidates, initial, entered, trimmed, neverEntered: [Int]
    }

    struct Budget: Encodable {
        let window, hostInputLimit, hostInputCost, responseLimit: Int
        let requestedOutput, effectiveOutput: Int?
    }

    let messages: [Entry]
    let references: [Source]
    let omitted: [String]
    let history: History
    let stages: Stages
    let budget: Budget
    let hostMS, refitMS: Double

    init(_ plan: ContextPlan, from start: Initial, model: ModelProfile, hostMS: Double,
         refitMS: Double, requestedOutput: Int? = nil, inputTokens: Int? = nil) throws {
        let context = plan.input
        stages = start.stages
        let transcript = start.transcript
        let last = try #require(transcript.firstIndex { $0.id == context.currentMessage.sourceMessageID })
        let prior = transcript.prefix(last)
        let offsets = Dictionary(uniqueKeysWithValues: prior.enumerated().map { ($1.id, $0) })
        func ids(_ source: [UUID]) -> Set<Int> { Set(source.compactMap { offsets[$0] }) }
        let recent = ids(start.recent)
        let initial = ids(start.initial)
        let entered = ids(Initial.ids(plan))
        history = History(count: last, bytes: prior.reduce(0) { $0 + $1.text.utf8.count },
            recentBytes: recent.reduce(0) { $0 + transcript[$1].text.utf8.count },
            eligible: ids(start.eligible).sorted(), recent: recent.sorted(), earlier: ids(start.earlier).sorted(),
            prepared: ids(start.prepared).sorted(), ranked: ids(start.ranked).sorted(),
            candidates: ids(start.prepared + start.ranked).sorted(), initial: initial.sorted(), entered: entered.sorted(),
            trimmed: initial.subtracting(entered).sorted(),
            neverEntered: prior.indices.filter { !initial.contains($0) && !entered.contains($0) })
        let window = model.contextLength ?? 65536 // Default local fixture
        let cost = ContextPurpose.estimatedCost(try context.reviewableText()) +
            context.history.count * 16 + context.images.count * 1024
        budget = Budget(window: window, hostInputLimit: ContextBudget(model: model, purpose: .reply).limit,
            hostInputCost: cost, responseLimit: start.responseLimit, requestedOutput: requestedOutput,
            effectiveOutput: inputTokens.map { min(requestedOutput ?? start.responseLimit, window - $0) })
        self.hostMS = hostMS
        self.refitMS = refitMS
        var rows = [Entry(role: "system", text: context.applicationInstructions)]
        for item in try context.renderedHistory() {
            rows.append(Entry(role: item.role.rawValue, text: item.text,
                              offset: item.sourceMessageID.flatMap { offsets[$0] }))
        }
        rows.append(Entry(role: "user", text: try context.currentTextWithReferences()))
        messages = rows
        references = try plan.trace.sources.map { cite in
            let block = try #require(context.blocks.first { $0.citation == cite.id })
            // Confirming an automatic candidate can retain the original
            // reply UUID. It is now a memory, not a replay of that answer.
            let offset = cite.kind == .memory ? nil : offsets[cite.location.id]
            return Source(offset: offset, role: offset.map { transcript[$0].role.rawValue },
                          citation: cite.id, label: cite.label, kind: cite.kind.rawValue,
                          position: cite.location.position, version: cite.location.version,
                          truncated: offset.map { transcript[$0].text != block.text })
        }
        omitted = plan.trace.omissions
    }
}
