import AidesCore
import AidesExecution
import Foundation

extension TurnSession {
    func proposedJobs(_ text: String, documentMenuDelivered: Bool = false,
                      apiCheckEachDelivered: Bool = false) throws -> [SubagentProtocol.Assignment]? {
        guard request.continuingTeam || text.utf8.count <= 4096 else { return nil }
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            if request.continuingTeam && !subagentMenu.isEmpty { throw LookupFailure.invalidResponse }
            return nil
        }
        guard root["spawn"] != nil || root["check"] != nil ||
                root["action"] as? String == SubagentProtocol.checkEachAction else { return nil }
        guard !subagentMenu.isEmpty else { throw SubagentProtocol.Invalid() }
        do {
            let apiDocuments = apiCheckEachDelivered ? apiCheckDocuments : []
            return try SubagentProtocol.spawn(text, local: local, continuing: request.continuingTeam,
                                               documents: documentMenuDelivered ? mappedDocuments : apiDocuments,
                                               checkEach: documentMenuDelivered && offersCheckEach,
                                               apiCheckEach: !apiDocuments.isEmpty)
        } catch { throw SubagentProtocol.Invalid() }
    }

    mutating func noteInterruptedTeam() {
        analysisGaps += 1
        recordTeam("Checks interrupted. Their reports are unavailable. Only use the original evidence still present.")
    }

    mutating func recordTeam(_ text: String) {
        items.append(.init(kind: .progress, source: .init(request.taskID, position: "subagents"),
                           scope: .chat(request.scope.chatID), label: "Independent checks • untrusted",
                           text: text, required: true, localOnly: local))
    }

    private func documentOutcomes(_ jobs: [SubagentJob], model: ModelProfile) -> [UUID: Int]? {
        let completed = jobs.filter { $0.progress.stage == .completed }
        guard model.kind == .mlx, request.continuingTeam,
              let selected = request.selection?.documents, selected.count == jobs.count,
              Set(selected).count == jobs.count,
              jobs.allSatisfy({ $0.progress.isFinished && $0.progress.continuing }),
              Set(completed.compactMap(\.resultCall)).count == completed.count,
              completed.allSatisfy({ ($0.progress.modelCalls ?? 0) > 0 && $0.result != nil }),
              Set(jobs.compactMap({ job -> UUID? in
                  if case let .document(id) = job.material { return id }
                  return nil
              })) == Set(selected) else { return nil }
        var verified = [UUID: Int]()
        for job in completed {
            if case let .document(id) = job.material { verified[id] = job.progress.ordinal }
        }
        return verified
    }

    /// Scheduling order can differ from the parent's citation order. Only
    /// the latter identifies an original in the final answer. The coordinator
    /// and durable records keep the full job identities and assignments.
    private struct DocumentFinding: Encodable {
        let citation: String
        let result: SubagentProtocol.Report
    }

    private func documentFindings(_ jobs: [SubagentJob], in source: ContextPlan) throws -> String? {
        var reports = [String: SubagentProtocol.Report]()
        for job in jobs {
            let blocks = try job.references(in: source)
            guard job.previous == nil, blocks.count == 1, let key = blocks.first?.citation,
                  let result = job.result, !result.quotes.isEmpty,
                  result.quotes.allSatisfy({ $0.citation == key }), reports[key] == nil else { return nil }
            reports[key] = result
        }
        let findings = source.input.blocks.compactMap { block -> DocumentFinding? in
            guard block.kind == .reference, let result = reports.removeValue(forKey: block.citation)
            else { return nil }
            return DocumentFinding(citation: block.citation, result: result)
        }
        guard reports.isEmpty, findings.count == jobs.count else { return nil }
        return try SubagentProtocol.json(findings)
    }

    /// All fits are local, and only a complete job and its checked references
    /// can survive one. Do not sacrifice approved originals for a report.
    fileprivate mutating func mergeChecks(_ jobs: [SubagentJob], source: ContextPlan, model: ModelProfile,
                                          localBudget: ContextBudget?) throws {
        var candidates = jobs
        var compacted = false
        while !candidates.isEmpty {
            try Task.checkCancellation()
            var staged = self
            do {
                let kept = candidates.filter { $0.result != nil || $0.previous != nil }
                let cited = Set(kept.flatMap(\.locations))
                for index in staged.items.indices where cited.contains(staged.items[index].source) {
                    staged.items[index].required = true
                }
                let missing = jobs.count - candidates.count
                let outcomes = missing == 0 && !compacted ? documentOutcomes(jobs, model: model) : nil
                var text: String
                if outcomes?.count == jobs.count, let findings = try documentFindings(jobs, in: source) {
                    text = findings
                } else {
                    text = try SubagentProtocol.json(candidates.map(\.update))
                }
                if missing > 0 {
                    // Non-completed jobs were already counted by collaborate.
                    staged.analysisGaps += jobs.filter { $0.progress.stage == .completed }.count -
                        candidates.filter { $0.progress.stage == .completed }.count
                    text = "Partial results. \(missing) checks omitted to fit. Do not claim full coverage.\n" + text
                }
                staged.recordTeam(text)
                let fitted = try staged.plan(.reply, model: model)
                if let budget = localBudget {
                    // MLX normally trims only when rendering. Reports are
                    // mandatory once attached, so first check whether even
                    // its smallest legal frame would still be too large.
                    var preview = fitted
                    while !budget.accommodates(preview.input) {
                        try Task.checkCancellation()
                        guard try preview.trimOptional() else { throw ModelExecutionError.inputLimit }
                    }
                }
                for job in kept {
                    guard try job.references(in: fitted) == job.references(in: source)
                    else { throw SubagentProtocol.Invalid() }
                    if request.continuingTeam { try job.verifyQuotes(in: fitted) }
                }
                // Bind the execution statement to this complete payload only.
                // Previous findings are useful evidence, but cannot stand in
                // for a successful dispatch and report in the current round.
                staged.documentChecks = nil
                if let outcomes, let packet = staged.items.last, packet.required,
                   packet.source.position == "subagents" {
                    staged.documentChecks = (.init(packet.source, packet.text), jobs.count, outcomes)
                }
                self = staged
                return
            } catch let error where error is ModelExecutionError || error is SubagentProtocol.Invalid {
                guard request.continuingTeam else { break }
                if !compacted {
                    compacted = true
                    // An earlier finding is superseded only if the same
                    // worker actually returned a verified replacement.
                    let stale = candidates.indices.filter {
                        candidates[$0].result != nil && candidates[$0].previous != nil
                    }
                    for index in stale { candidates[index].previous = nil }
                    if !stale.isEmpty { continue }
                }
                // Never split a report or a quotation. Keep new completed
                // checks in preference to old checks and status-only rows.
                let removed = candidates.indices.min { left, right in
                    let a = candidates[left], b = candidates[right]
                    let hasA = a.result != nil || a.previous != nil
                    let hasB = b.result != nil || b.previous != nil
                    if hasA != hasB { return !hasA }
                    return (a.progress.ended ?? .distantPast) < (b.progress.ended ?? .distantPast)
                }
                guard let removed else { break }
                candidates.remove(at: removed)
            }
        }
        noteInterruptedTeam()
    }
}

extension TurnPreparation {
    func collaborate(_ jobs: [SubagentJob], turn: inout TurnSession, model: ModelProfile, step: Int) async throws {
        let original = try turn.plan(.reply, model: model)
        let parent = DispatchPolicy(claim: claim, model: model, plan: original, registry: registry)
        let session = SubagentSession(runtime: self, model: model, parent: original,
                                      continuing: turn.request.continuingTeam)
        do {
            try parent.validate(await gateway.store.snapshot())
            let results = try await session.run(jobs, turn: &turn, step: step)
            let budget = session.continuing && model.kind.isLocal ? ContextBudget(model: model, purpose: .reply) : nil
            let updated = try turn.plan(.reply, model: model)
            try DispatchPolicy(claim: claim, model: model, plan: updated, registry: registry)
                .validate(await gateway.store.snapshot())
            turn.analysisGaps += results.filter { $0.progress.stage != .completed }.count
            try turn.mergeChecks(results, source: updated, model: model, localBudget: budget)
        } catch is SteeringChanged {
            // A new instruction can narrow any source. Close the old inbox
            // and rebuild from original evidence only under the new limits.
            for job in try await gateway.store.subagents(claim) where !job.isFinished {
                try await gateway.store.updateSubagent(claim, event: .finish(job.id, .cancelled, round: job.round))
            }
            _ = try turn.syncSteering(in: await gateway.store.snapshot())
            turn.noteInterruptedTeam()
        }
    }
}
