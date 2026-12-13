import AidesCore
import AidesExecution
import Foundation

extension TurnSession {
    mutating func plan(_ purpose: ContextPurpose, model: ModelProfile) throws -> ContextPlan {
        let lookup = purpose == .lookup
        guard lookup || purpose == .reply else { throw StorageError("Unexpected chat purpose.") }
        var trace = ContextTrace()
        trace.omissions = omissions
        trace.calls = calls + (lookup ? 0 : 1)
        trace.approved = !local
        var candidates = lookup ? planningItems() : items
        if !lookup {
            let hints = items.filter { $0.kind == .reference }.prefix(3).map { String($0.text.prefix(500)) }
            if !hints.isEmpty {
                let memory = NoteSource(notes: catalog.notes.filter { $0.type != .instruction }, question: hints.joined(separator: " "),
                                        cutoff: request.cutoff, excluded: Set(base.history.compactMap(\.sourceMessageID)))
                candidates += try memory.items(in: request.scope, purpose: .reply, budget: 2048)
            }
        }
        if !lookup && calls > 0 && !candidates.contains(where: { $0.kind == .reference || $0.kind == .history || $0.kind == .memory }) {
            let status = "No matching evidence found."
            if !trace.omissions.contains(status) { trace.omissions.append(status) }
            candidates.append(.init(kind: .progress, source: .init(request.taskID), scope: .chat(request.scope.chatID),
                                    label: "Lookup status", text: status, required: true, localOnly: local))
        }
        trace.candidateCount = candidates.count
        if !lookup && !base.attachments.isEmpty {
            trace.attachmentLabels = base.attachments.enumerated().map {
                "A" + String($0.offset + 1) + " · " + $0.element.name + ($0.element.truncated == true ? " …" : "")
            }
        }
        let order: [ContextKind] = [.instruction, .skill, .progress, .history, .memory, .reference]
        var selected = [ContextItem]()
        var seen = Set<SourceLocation>()
        for kind in order where purpose.allowed.contains(kind) {
            for item in candidates where item.kind == kind {
                guard request.scope.path.contains(item.scope), local || !item.localOnly,
                      (item.expires ?? .distantFuture) > .now else {
                    if item.required { throw StorageError("Required context is no longer authorized.") }
                    continue
                }
                if seen.insert(item.source).inserted { selected.append(item) }
            }
        }
        var blocks = [ContextBlock]()
        var optional = [(String, Int)]()
        for item in selected {
            let key = "R\(blocks.count + 1)"
            blocks.append(ContextBlock(item.kind, citation: key, label: item.label, text: item.text))
            trace.sources.append(.init(id: key, kind: item.kind, location: item.source, label: item.label))
            if !item.required { optional.append((key, item.score)) }
        }
        let input = ModelContext(applicationInstructions: lookup ? Lookup.rules : base.applicationInstructions,
            preference: lookup ? nil : base.preference, history: lookup ? [] : base.history,
            currentMessage: base.currentMessage, attachments: lookup ? [] : base.attachments)
        let fitted = try ContextBudget(model: model, lookup: lookup)
            .fit(input, blocks: blocks, scores: Dictionary(uniqueKeysWithValues: optional))
        if fitted.history.count < input.history.count { trace.omissions.append("Older turns trimmed to fit.") }
        trace.restricted = history.inheritsRestrictions || !blocks.isEmpty || !input.attachments.isEmpty || request.selection?.reference != nil
        // Standing rules have the same access lifetime as the pinned path. One-time sources never replay.
        if local && input.attachments.isEmpty && request.selection?.reference == nil &&
            selected.allSatisfy({ $0.kind == .instruction && $0.expires == nil }) {
            trace.localReplayRevision = request.scope.revision
        }
        trace = try Self.finalTrace(trace, for: fitted)
        return ContextPlan(purpose: purpose, input: fitted, trace: trace)
    }

    static func finalTrace(_ original: ContextTrace, for input: ModelContext) throws -> ContextTrace {
        var trace = original
        let keys = Set(input.blocks.map(\.citation))
        trace.sources.removeAll { !keys.contains($0.id) }
        if trace.sources.count < original.sources.count { trace.omissions.append("Optional context trimmed to fit.") }
        trace.estimatedBytes = try input.inputBytes()
        return trace
    }
}
