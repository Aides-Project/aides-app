import AidesCore
import AidesExecution
import Foundation

extension TurnSession {
    func proposedJobs(_ text: String) throws -> [SubagentProtocol.Assignment]? {
        guard text.utf8.count <= 4096,
              let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              root["spawn"] != nil else { return nil }
        guard !subagentMenu.isEmpty else { throw SubagentProtocol.Invalid() }
        do {
            guard let jobs = try SubagentProtocol.spawn(text, local: local) else { return nil }
            return try SubagentMessage(base.currentMessage.text).initialAssignments(jobs)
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
}

extension TurnPreparation {
    func collaborate(_ jobs: [SubagentJob], turn: inout TurnSession, model: ModelProfile, step: Int) async throws {
        let original = try turn.plan(.reply, model: model)
        let parent = DispatchPolicy(claim: claim, model: model, plan: original, registry: registry)
        let session = SubagentSession(runtime: self, model: model, parent: original,
                                      deadline: clock.now() + .seconds(90))
        do {
            try parent.validate(await gateway.store.snapshot())
            let results = try await session.run(jobs, turn: &turn, step: step)
            let updated = try turn.plan(.reply, model: model)
            try parent.validate(await gateway.store.snapshot())
            turn.analysisGaps += results.filter { $0.progress.stage != .completed }.count
            var staged = turn
            do {
                // A later model template retry may discard optional content.
                // Originals that support an included report must remain pinned.
                let cited = Set(results.filter { $0.result != nil || $0.previous != nil }.flatMap(\.locations))
                for index in staged.items.indices where cited.contains(staged.items[index].source) {
                    staged.items[index].required = true
                }
                staged.recordTeam(try SubagentProtocol.json(results.map(\.update)))
                let fitted = try staged.plan(.reply, model: model)
                // Never retain a report when its evidence was trimmed or its
                // citation changed during the second fit.
                for job in results where job.result != nil || job.previous != nil {
                    guard try job.references(in: fitted) == job.references(in: updated)
                    else { throw SubagentProtocol.Invalid() }
                }
                turn = staged
            } catch let error where error is ModelExecutionError || error is SubagentProtocol.Invalid {
                turn.noteInterruptedTeam()
            }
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
