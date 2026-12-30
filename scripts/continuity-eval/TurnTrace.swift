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
    let restrictionReasons: [String]
    let observedSelection: Bool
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
        excludesHistory = pin.basis?.blocksEarlierChat == true
        trims = frames.indices.dropFirst().map { step in
            let old = frames[step - 1], new = frames[step]
            return Trim(step: step, beforeCost: old.cost, afterCost: new.cost,
                beforeBytes: old.bytes, afterBytes: new.bytes,
                removedMessages: old.messages.subtracting(new.messages).sorted(),
                removedReferences: old.references.filter { new.references[$0.key] != $0.value }.values.sorted(),
                addedReferences: new.references.filter { old.references[$0.key] != $0.value }.values.sorted())
        }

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
        restrictionReasons = reasons

        let s = start.stages
        referencePriorityObserved = s.priorityReferences != nil
        var flags = [[String]](repeating: [], count: offsets.count)
        func mark(_ name: String, _ positions: some Sequence<Int>) {
            for i in Set(positions) { flags[i].append(name) }
        }
        let indexed = Set(start.eligible.compactMap { offsets[$0] })
        mark("indexed", indexed)
        if let seen = start.observed {
            for key in ["beforeFit", "beforeReferenceFit"] {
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
        if let count = history.recentSinceGap {
            mark("beforeRecentGap", start.prepared.dropLast(count).compactMap { offsets[$0] })
        }
        mark("ranked", s.rank.map(\.offset))
        mark("required", s.rank.filter(\.required).map(\.offset))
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
