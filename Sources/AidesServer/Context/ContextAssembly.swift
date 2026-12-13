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
        var fitted = try input.including(blocks, localOnly: local, removalOrder: optional.sorted { $0.1 < $1.1 }.map(\.0))
            .fittingRequestLimit()
        if !local {
            let window = min(32768, model.contextLength ?? 32768)
            let limit = window - min(window / 4, lookup ? 512 : 2048) - 512
            while try Self.tokens(fitted) > limit {
                guard let reduced = fitted.discardingOldestOptionalContent() else { throw ModelExecutionError.inputLimit }
                fitted = reduced
            }
        }
        trace.restricted = history.inheritsRestrictions || !blocks.isEmpty || !input.attachments.isEmpty || request.selection?.reference != nil
        // Standing rules have the same access lifetime as the pinned path. One-time sources never replay.
        if local && input.attachments.isEmpty && request.selection?.reference == nil &&
            selected.allSatisfy({ $0.kind == .instruction && $0.expires == nil }) {
            trace.localReplayRevision = request.scope.revision
        }
        trace = try Self.finalTrace(trace, for: fitted)
        return ContextPlan(purpose: purpose, input: fitted, trace: trace)
    }

    private static func tokens(_ context: ModelContext) throws -> Int {
        let text = try context.reviewableText()
        let ascii = text.utf8.filter { $0 < 128 }.count
        return ascii / 2 + (text.utf8.count - ascii) * 2 / 3 + 16 * context.history.count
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
