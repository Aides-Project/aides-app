// CPU-only. Only ordinal positions leave the probe, never a fixture ID,
// workspace key, request, citation, content digest or free-form string.
private struct TurnTrace: Encodable {
    struct Frame {
        let cost, bytes: Int
        let messages: Set<Int>
        let references: [String: Int]
        let changedReferences: Set<Int>

        init(_ plan: ContextPlan, offsets: [UUID: Int], transcript: [Message]) throws {
            let input = plan.input
            cost = ContextPurpose.estimatedCost(try input.reviewableText()) +
                input.history.count * 16 + input.images.count * 1024
            bytes = plan.trace.estimatedBytes
            messages = Set(try input.history.map { item in
                try #require(item.sourceMessageID.flatMap { offsets[$0] })
            })
            var refs = [String: Int]()
            var changed = Set<Int>()
            for cite in plan.trace.sources where cite.kind == .history {
                let offset = try #require(offsets[cite.location.id])
                let block = try #require(input.blocks.first { $0.citation == cite.id })
                refs[cite.id] = offset
                if block.text != transcript[offset].text { changed.insert(offset) }
            }
            references = refs
            changedReferences = changed
        }
    }

    struct Trim: Encodable {
        let step, beforeCost, afterCost, beforeBytes, afterBytes: Int
        let removedMessages, removedReferences, addedReferences: [Int]
    }
    struct Turn: Encodable {
        let turn, originalBytes: Int
        let user, assistant: [String]
        let messageGroupPriority: String
    }
    let initialWindow, initialLimit, initialCost, smallLimit, smallCost: Int
    let initialFitSteps = "unobserved"
    let excludesHistory, referencePriorityObserved: Bool
    let turns: [Turn]
    let trims: [Trim]
    var refit: Refit?
    let restrictionReasons: [String]
    let observedSelection: Bool
    let unresolvedOmission: Bool?
    var requestOmissions: [Int]?
    var withheldCopies: [Int]?

    init(_ start: FittedInput.Initial, frames: [Frame], model: ModelProfile, small: ModelProfile,
         history: ChatHistory, policy: DispatchPolicy, pin: ContextRequest, state: ServerState,
         offsets: [UUID: Int]) throws {
        let first = try #require(frames.first)
        let last = try #require(frames.last)
        initialWindow = model.contextLength ?? 65536
        initialLimit = ContextBudget(model: model, purpose: .reply).limit
        smallLimit = ContextBudget(model: small, purpose: .reply).limit
        initialCost = first.cost
        smallCost = last.cost
        excludesHistory = pin.basis?.recall?.excludesHistory == true
        trims = frames.indices.dropFirst().map { step in
            let old = frames[step - 1], new = frames[step]
            return Trim(step: step, beforeCost: old.cost, afterCost: new.cost,
                beforeBytes: old.bytes, afterBytes: new.bytes,
                removedMessages: old.messages.subtracting(new.messages).sorted(),
                removedReferences: old.references.filter { new.references[$0.key] != $0.value }.values.sorted(),
                addedReferences: new.references.filter { old.references[$0.key] != $0.value }.values.sorted())
        }

        let view = Mirror(reflecting: history)
        let omitted = view.descendant("omittedTurns") as? Set<UUID>
        let copies = view.descendant("omittedCopies") as? Set<UUID>
        requestOmissions = omitted.map { $0.compactMap { offsets[$0] }.sorted() }
        withheldCopies = copies.map { $0.compactMap { offsets[$0] }.sorted() }
        unresolvedOmission = view.descendant("unresolvedOmission") as? Bool
        observedSelection = start.observed != nil
        var reasons = [String]()
        let plan = policy.plan
        if plan.trace.restricted {
            reasons.append("restrictedTrace")
            if plan.trace.localHistory != nil { reasons.append("localHistory") }
            if plan.trace.localReplayRevision != nil { reasons.append("localReplay") }
            if plan.trace.localMemory != nil { reasons.append("localMemory") }
            let active = Set(plan.input.history.compactMap(\.sourceMessageID))
            if !active.isDisjoint(with: history.restrictedIDs) { reasons.append("inherited") }
            for name in Set(plan.trace.sources.map { $0.kind.rawValue }).sorted() { reasons.append("source." + name) }
        }
        if !plan.input.attachments.isEmpty { reasons.append("attachment") }
        if pin.selection != nil { reasons.append("selection") }
        if excludesHistory { reasons.append("excludesHistory") }
        if omitted?.isEmpty == false || unresolvedOmission == true { reasons.append("turnOmission") }
        restrictionReasons = reasons

        #if __COMPARE_REFIT__
        refit = try Self.compare(start, history, policy, pin, state, offsets, first, last, small)
        #endif

        let s = start.stages
        referencePriorityObserved = s.priorityReferences != nil
        var flags = [[String]](repeating: [], count: offsets.count)
        func mark(_ name: String, _ positions: some Sequence<Int>) {
            for i in Set(positions) { flags[i].append(name) }
        }
        let indexed = Set(start.eligible.compactMap { offsets[$0] })
        mark("indexed", indexed)
        for i in (requestOmissions ?? []) { mark("requestOmission", [i, i+1]) }
        for i in (withheldCopies ?? []) { mark("withheldCopy", [i, i+1]) }
        if let seen = start.observed {
            for key in ["linkedOriginal", "taskSuppressed", "taskSelected", "taskQuote", "beforeFit", "beforeReferenceFit",
                        "promoted", "deprioritized", "favored", "linkedOriginal"] {
                mark(key, (seen[key] ?? []).compactMap { offsets[$0] })
            }
            let before = Set((seen["beforeFit"] ?? []).compactMap { offsets[$0] })
            let citations = Set((seen["beforeReferenceFit"] ?? []).compactMap { offsets[$0] })
            mark("removedBeforeFit", start.prepared.compactMap { offsets[$0] }.filter { !before.contains($0) })
            mark("lostInitialMessage", before.subtracting(first.messages))
            mark("lostInitialReference", citations.subtracting(first.references.values))
        }
        mark("notIndexed", flags.indices.filter { !indexed.contains($0) })
        mark("restrictedPair", s.blockedHistory)
        mark("restrictedReply", s.restrictedReply)
        mark("attachment", s.attachment)
        mark("deviceAction", s.deviceAction)
        mark("echo", s.echo)
        mark("derived", s.derived)
        mark("recent", start.recent.compactMap { offsets[$0] })
        mark("earlier", start.earlier.compactMap { offsets[$0] })
        mark("prepared", start.prepared.compactMap { offsets[$0] })
        if let key = history.keyed {
            mark("outsideKeyRange", start.prepared.compactMap { id -> Int? in
                guard let position = history.order[id], !key.range.contains(position) else { return nil }
                return offsets[id]
            })
        }
        if let count = history.recentSinceGap, !s.queryHistorical {
            mark("beforeRecentGap", start.prepared.dropLast(count).compactMap { offsets[$0] })
        }
        mark("ranked", s.rank.map(\.offset))
        mark("required", s.rank.filter(\.required).map(\.offset))
        mark("task", s.taskTurns)
        mark("revisionCandidate", s.revisionCandidates)
        mark("revision", s.revisions)
        mark("related", s.related)
        mark("decisionGroup", policy.plan.dependencies.decisionGroup.compactMap { offsets[$0] })
        mark("priorityMessage", s.priority ?? [])
        mark("priorityReference", s.priorityReferences ?? [])
        mark("initialMessage", first.messages)
        mark("initialReference", first.references.values)
        mark("initialChangedReference", first.changedReferences)
        mark("smallMessage", last.messages)
        mark("smallReference", last.references.values)
        mark("smallChangedReference", last.changedReferences)

        // The fixture submits whole turns. Check the actual reply pin
        // before treating the positions as one historical exchange.
        turns = try stride(from: 0, to: offsets.count, by: 2).map { i in
            let user = start.transcript[i], reply = start.transcript[i + 1]
            try #require(user.role == .user && reply.role == .assistant)
            try #require(state.context.requests[reply.id]?.origin == user.id)
            if !state.includesOriginal(user.id, through: pin.cutoff) { flags[i].append("excluded") }
            let priority: String
            if !first.messages.contains(i) && !first.messages.contains(i + 1) { priority = "absent" }
            else if let high = s.priority, let low = s.lowerPriority, first.messages.contains(i) {
                if high.contains(i) || (first.messages.contains(i + 1) && high.contains(i + 1)) { priority = "evidence" }
                else { priority = low.contains(i) ? "lower" : "ordinary" }
            } else { priority = "unknown" }
            return Turn(turn: i / 2 + 1, originalBytes: user.text.utf8.count + reply.text.utf8.count,
                        user: flags[i], assistant: flags[i + 1], messageGroupPriority: priority)
        }
    }
}

// CPU comparison only. Never retrieve, replace or authorize additional data.
private extension TurnTrace {
    struct Refit: Encodable {
        let reason: String
        var anchors = [Int](), paired = [Int](), background = [Int]()
        var saved = [Int](), displaced = [Int]()
        var outsideFocus = [Int](), otherIdentifier = [Int](), lostFocus = [Int]()
        var steps = 0
        var cost: Int?, bytes: Int?
    }

    #if __COMPARE_REFIT__
    static func compare(_ start: FittedInput.Initial, _ history: ChatHistory, _ policy: DispatchPolicy,
                        _ pin: ContextRequest, _ state: ServerState, _ offsets: [UUID: Int],
                        _ first: Frame, _ last: Frame, _ small: ModelProfile) throws -> Refit {
        let plan = policy.plan, input = plan.input, stages = start.stages
        let budget = ContextBudget(model: small, purpose: .reply)
        guard !budget.accommodates(input) else { return Refit(reason: "fits") }
        guard policy.model.kind == .mock, plan.purpose == .reply, pin.projectWork == nil,
              plan.dependencies.projectTool == nil else { return Refit(reason: "notFixtureReply") }
        guard plan.presentationOffer == nil, plan.chartClarification == nil,
              plan.canvasInput == nil else { return Refit(reason: "presentation") }
        guard plan.sideQuestionID == nil, plan.steering.sequence == 0, input.userUpdates.isEmpty,
              pin.queuedAfter == nil else { return Refit(reason: "followUp") }
        guard plan.verifiedIDs.isEmpty, !plan.verifiedReport, plan.fittedReads == nil,
              plan.unresolved == 0 else { return Refit(reason: "toolEvidence") }
        let view = Mirror(reflecting: history)
        guard (view.descendant("omittedTurns") as? Set<UUID>)?.isEmpty != false,
              (view.descendant("unresolvedOmission") as? Bool) != true else { return Refit(reason: "turnOmission") }
        guard !plan.trace.restricted, input.attachments.isEmpty, pin.selection == nil,
              pin.basis?.recall?.excludesHistory != true else { return Refit(reason: "restricted") }
        guard !history.previousUnavailable else { return Refit(reason: "gap") }
        guard !stages.queryContinues, !stages.queryHistorical, !stages.queryChoice,
              stages.queryBytes <= 512 else { return Refit(reason: "ambiguous") }
        let mirror = Mirror(reflecting: input)
        let high = try #require(mirror.descendant("evidenceMessages") as? Set<UUID>)
        let low = try #require(mirror.descendant("lowerPriorityTurns") as? Set<UUID>)
        let citations = try #require(mirror.descendant("evidenceCitations") as? Set<String>)
        let question = input.currentMessage.text
        guard RecallPolicy.direct(question) == question, !TaskContext.startsScope(question) else {
            return Refit(reason: "scope")
        }
        let topic = TaskContext.recentSubject(question)
        guard topic.identifiers.count <= 1, topic.hasIdentifier || topic.searchTerms.count >= 2 else {
            return Refit(reason: "weakTopic")
        }
        var blocked = Set(stages.deviceAction + stages.attachment + stages.restrictedReply)
        blocked.formUnion(stages.echo + stages.derived + stages.blockedHistory)
        if let count = history.recentSinceGap {
            blocked.formUnion(start.prepared.dropLast(count).compactMap { offsets[$0] })
        }
        let allowed = first.messages.subtracting(blocked)
        var usable = [Int](), anchors = Set<Int>(), linked = Set<Int>()
        var words = [Int: Set<String>]()
        var different = Set<Int>(), neighbours = Set<Int>()
        let transcript = start.transcript
        for i in first.messages.sorted() where i.isMultiple(of: 2) {
            let user = transcript[i], reply = transcript[i + 1]
            guard allowed.contains(i), allowed.contains(i + 1),
                  let pair = history.localPairs[user.id], pair.reply == reply.id,
                  history.taskTurns.indices.contains(pair.slot), !pair.derived,
                  pair.updatedUserText == nil, pair.updatedAssistantText == nil,
                  history.keyed?.range.contains(i) != false,
                  user.text.utf8.count <= 2048, RecallPolicy.direct(user.text) == user.text else { continue }
            let source = HistoryQuery(user.text)
            let terms = Set(source.searchTerms)
            if topic.hasIdentifier, !source.identifiers.isSubset(of: topic.identifiers) { different.insert(i) }
            usable.append(i)
            words[i] = terms
            if topic.hasIdentifier ? topic.identifiers.isSubset(of: terms) : topic.strongTopic(in: terms) {
                anchors.insert(i)
            }
        }
        guard !anchors.isEmpty else { return Refit(reason: "noAnchor") }
        let active = Set(usable)
        for i in usable where i > 0 && active.contains(i - 2) {
            let response = transcript[i], proposal = transcript[i - 1]
            guard TaskContext.adjacentResponse(proposal, reply: response),
                  anchors.contains(i - 2) || anchors.contains(i) else { continue }
            // An adjacent answer could decline or qualify the proposal.
            // Keep ordinary priority without marking that as an adoption.
            if anchors.contains(i - 2) { neighbours.insert(i) }
            guard case .adopt? = DecisionResponse(response.text) else { continue }
            linked.formUnion([i - 2, i])
        }
        // Matching an assistant assertion alone cannot establish the topic.
        let subject = Set(topic.searchTerms).union(anchors.flatMap { words[$0] ?? [] })
        var background = Set<Int>()
        let latest = first.messages.max().map { $0 - 1 }
        for i in usable {
            let user = transcript[i]
            guard i != latest, !neighbours.contains(i), !linked.contains(i), !anchors.contains(i),
                  !high.contains(user.id),
                  !high.contains(transcript[i + 1].id), !low.contains(user.id),
                  let terms = words[i], !terms.isEmpty, terms.isDisjoint(with: subject),
                  !TaskContext.startsScope(user.text), !TaskContext.amendment(user.text),
                  !TaskContext.hasChoice(user.text), DecisionResponse(user.text) == nil else { continue }
            background.insert(i)
        }
        var result = Refit(reason: background.isEmpty ? "noBackground" : "compared")
        result.anchors = anchors.sorted()
        result.paired = linked.sorted()
        result.background = background.sorted()
        guard !background.isEmpty else { return result }
        let lower = low.union(background.map { transcript[$0].id })
        let reordered = input.prioritizing(citations: citations, messages: high, lowerPriority: lower)
        let wire = try input.reviewableText()
        try #require(try reordered.reviewableText() == wire)
        var trial = ContextPlan(purpose: plan.purpose, input: reordered, trace: plan.trace,
                                dependencies: plan.dependencies)
        // OperationFixture creates a project chat. Preserve the original
        // capability bit even for ordinary replies with no project operation.
        trial.projectDraftsAllowed = plan.projectDraftsAllowed
        while !budget.accommodates(trial.input) {
            try #require(try trial.trimOptional())
            result.steps += 1
        }
        let dispatch = DispatchPolicy(claim: policy.claim, model: policy.model, plan: trial, registry: policy.registry)
        try dispatch.validate(state)
        try dispatch.validateMaterial(state)
        let actual = try Frame(trial, offsets: offsets, transcript: transcript)
        try #require(actual.messages.isSubset(of: first.messages))
        guard actual.references == last.references && actual.changedReferences == last.changedReferences
        else { return Refit(reason: "referenceChange") }
        try #require(try trial.input.inputBytes() == trial.trace.estimatedBytes)
        result.saved = actual.messages.subtracting(last.messages).sorted()
        result.displaced = last.messages.subtracting(actual.messages).sorted()
        // Count collateral changes independently from matching an anchor.
        // Host scope and identity checks cannot establish answer quality.
        let focus = anchors.union(linked)
        result.outsideFocus = result.saved.filter { $0.isMultiple(of: 2) && !focus.contains($0) }
        result.otherIdentifier = result.saved.filter(different.contains)
        result.lostFocus = result.displaced.filter(focus.contains)
        result.cost = actual.cost
        result.bytes = actual.bytes
        return result
    }
    #endif
}
