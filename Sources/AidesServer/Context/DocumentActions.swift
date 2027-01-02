import AidesCore
import AidesExecution
import Foundation

extension TurnSession {
    mutating func compositeResult(_ result: CallResult, plan: ContextPlan,
                                  latest: @Sendable () async -> ServerState) async throws -> BatchObservation? {
        let offered = plan.dependencies.composition.map { plan.input.applicationInstructions.contains($0) } ?? false
        #if DEBUG
        return try await ModelGateway.$currentCallID.withValue(result.id) {
            try await evaluateComposite(result.output.text, latest: latest, delivered: offered)
        }
        #else
        return try await evaluateComposite(result.output.text, latest: latest, delivered: offered)
        #endif
    }

    enum DocumentOutcome { case answer, changed }

    /// Consume only a complete action for a menu in this particular request.
    /// A page exposes no other capabilities, even if a previous menu did.
    mutating func manageDocument(_ result: CallResult, plan: ContextPlan, claim: ClaimedReply,
                                 store: StateStore<ServerState>) async throws -> DocumentOutcome? {
        let root = try? SubagentProtocol.object(result.output.text, unsignedIntegersOnly: true, byteLimit: nil)
        let isolated = plan.dependencies.document?.isolated == true
        let toolPage = plan.dependencies.document?.toolPage == true
        let separatePage = isolated || toolPage
        // Record the last requested range even when the next decision
        // is an ordinary query, resume, or a direct answer.
        if toolDocument.reading, let frame = await store.snapshot().context.calls[result.id],
           frame.taskID == claim.run.id, frame.attemptID == claim.owner.attemptID, frame.receivedAt != nil,
           frame.documentFrame?.toolWitness == ToolContextDocument.witness(plan.input) {
            toolDocument.acknowledge(plan.input, dependencies: plan.dependencies)
        }
        documentCursor.message = nil
        guard separatePage || root?["context"] != nil else { return nil }
        guard let sent = plan.dependencies.document, let nonce = sent.nonce, let book = workingDocument,
              book.revision == sent.revision, WorkingDocument.authorized(request) else {
            throw RejectedProposal.invalidRequest
        }
        if isolated {
            guard let part = sent.fragments.values.first, sent.fragments.count == 1, part.change == nil,
                  documentCursor.reading?.reply == part.source.reply,
                  documentCursor.reading?.start == part.start else { throw ObsoleteAttempt() }
            documentCursor.earlier[part.source, default: IndexSet()].insert(integersIn: part.start..<part.end)
            if !documentCursor.opened.contains(part) { documentCursor.opened.append(part) }
        }
        if separatePage {
            guard root != nil else { throw RejectedProposal.malformed }
            if root == ["action": .string("answer")] {
                documentCursor.reading = nil
                choseDirectAnswer = true
                return .answer
            }
        }
        guard root?.count == 1, let command = root?["context"]?.objectValue,
              command["version"] == .string(nonce) else { throw RejectedProposal.invalidRequest }
        if separatePage && command.count == 2 && command["resume"] == .bool(true) {
            documentCursor.reading = nil
            documentCursor.carry = nil
            documentCursor.message = "Back at the menu. This return did not edit the document."
            return .changed
        }
        guard let action = ["read", "compress", "restore"].first(where: { command[$0] != nil }),
              let id = command[action]?.stringValue else { throw RejectedProposal.invalidRequest }
        let keys = Set(command.keys).subtracting(["version", action])
        guard (action == "read" && (keys.isEmpty || (keys == ["offset"] ||
                keys == ["offset", "summary"] && command["summary"]?.stringValue != nil) && command["offset"]?.intValue != nil)) ||
              (action == "compress" && keys == ["summary"] && command["summary"]?.stringValue != nil) ||
              (action == "restore" && keys.isEmpty) else { throw RejectedProposal.invalidRequest }
        let start = command["offset"]?.intValue ?? 0
        let summary = command["summary"]?.stringValue
        if !isolated, id.hasPrefix("g") {
            let live = await store.snapshot()
            guard let call = live.context.calls[result.id], call.taskID == claim.run.id,
                  call.attemptID == claim.owner.attemptID, call.receivedAt != nil,
                  let witness = call.documentFrame?.toolWitness,
                  witness == ToolContextDocument.witness(plan.input) else { throw RejectedProposal.invalidRequest }
            do {
                try manageToolDocument(id, action: action, offset: start, summary: summary,
                                       input: plan.input, dependencies: plan.dependencies)
            } catch LookupFailure.invalidResponse { throw RejectedProposal.invalidRequest }
            documentCursor.message = "Tool context updated."
            return .changed
        }
        guard !toolPage, let pair = book.pair(id), let directory = sent.directory,
              directory == book.slots else { throw RejectedProposal.invalidRequest }
        if isolated, pair.reply.id != documentCursor.reading?.reply {
            // No other page can receive this page's edits or its carried abstract.
            guard action == "read", summary == nil else { throw RejectedProposal.invalidRequest }
        }
        if action == "read" {
            let state = await store.snapshot()
            _ = try claim.index(in: state)
            guard let pin = state.context.requests[claim.run.id], pin.steering == request.steering,
                  let actual = state.context.calls[result.id], actual.taskID == claim.run.id,
                  actual.attemptID == claim.owner.attemptID, actual.purpose == .lookup,
                  actual.modelID == pin.modelID, actual.dispatchedAt != nil, actual.receivedAt != nil,
                  actual.subagent == nil, let frame = actual.documentFrame,
                  frame.runtime?.contains("read") == true, (frame.isolated == true) == isolated
            else { throw ObsoleteAttempt() }
            let live = try state.liveDocument(pin)
            guard live.revision == sent.revision, live.slots == directory,
                  live.pair(id)?.source == pair.source else { throw ObsoleteAttempt() }
            guard start >= 0, start < pair.original.utf8.count,
                  pair.original.utf8.dropFirst(start).first.map({ $0 & 0xc0 != 0x80 }) == true
            else { throw RejectedProposal.invalidRequest }
            if let summary {
                guard isolated, let part = sent.fragments.values.first,
                      part.end == start, part.start == (sent.prefix?.through ?? 0),
                      !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      summary.utf8.count < start, HistoryClassification.level(summary) == .ordinary,
                      ServerState.safeNote(summary) else { throw RejectedProposal.invalidRequest }
                let proof = WorkingDocument.Prefix(call: result.id, through: start, digest: DocumentFrame.digest(summary))
                documentCursor.carry = (part.source, proof, summary)
            } else { documentCursor.carry = nil }
            documentCursor.reading = (pair.reply.id, start)
            return .changed
        }
        if let summary {
            guard isolated, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  summary.utf8.count < pair.original.utf8.count, HistoryClassification.level(summary) == .ordinary,
                  ServerState.safeNote(summary) else { throw RejectedProposal.invalidRequest }
            guard let page = sent.fragments.values.first,
                  page.start == (sent.prefix?.through ?? 0), page.end == pair.original.utf8.count else {
                documentCursor.message = "No change. A whole exchange requires either all bytes or a carried summary covering the prefix before its final page."
                return .changed
            }
        } else if book.active[pair.reply.id] == nil {
            throw RejectedProposal.invalidRequest
        }
        let updates = request.steering
        let changed = try await store.update { state -> WorkingDocument in
            try Task.checkCancellation()
            _ = try claim.index(in: state)
            let task = claim.run.id
            guard let pin = state.context.requests[task], pin.steering == updates,
                  let call = state.context.calls[result.id], call.taskID == task, call.purpose == .lookup,
                  call.attemptID == claim.owner.attemptID, call.modelID == pin.modelID, call.subagent == nil,
                  call.dispatchedAt != nil, call.receivedAt != nil, call.documentFrame != nil,
                  pin.documentChanges?.contains(where: { $0.call == result.id }) != true else { throw ObsoleteAttempt() }
            let live = try state.liveDocument(pin)
            guard live.revision == sent.revision, live.slots == directory, live.order < Int.max,
                  live.pair(id)?.source == pair.source else { throw ObsoleteAttempt() }
            let change = WorkingDocument.Change(order: live.order + 1, call: result.id, source: pair.source,
                creator: task, origin: pin.origin, originalFloor: state.contextVisibility?[pin.origin],
                updates: try updates.editStamp(), summary: summary,
                seal: WorkingDocument.seal(pair.source, call: result.id, origin: pin.origin, text: summary ?? ""))
            var updated = pin
            updated.documentChanges = (pin.documentChanges ?? []) + [change]
            state.context.requests[task] = updated
            let next = try state.liveDocument(updated)
            guard next.revision == result.id,
                  summary == nil || next.active[pair.reply.id]?.call == result.id
            else { throw RejectedProposal.invalidRequest }
            state.revise()
            return next
        }
        workingDocument = changed
        documentCursor.carry = nil
        documentCursor.opened.removeAll { $0.source == pair.source }
        // An edit is complete. Return to the ordinary menu with the new
        // representation available for this turn. It is not a request for
        // another isolated editing session.
        documentCursor.reading = nil
        if summary == nil {
            documentCursor.opened.append(.init(source: pair.source, bytes: pair.original.utf8.count))
            documentCursor.message = "Current form of \(id): original. Use read with an offset for any omitted part."
        } else {
            documentCursor.message = "Current form of \(id): summary."
        }
        return .changed
    }
}
