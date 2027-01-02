import AidesCore
import AidesExecution
import Foundation

/// Only previously retained, generated turns can become local context.
/// A gap, an old receipt or an unverified source ends the usable suffix.
enum HomeReplyHistory {
    static func indices(_ record: HomeAgentLedger.Conversation, model: ModelProfile?) -> [Int] {
        guard record.value.itemID == nil, record.value.itemVersion == nil,
              record.lastWasDraft != true, let model else { return [] }
        let turns = record.value.turns
        let count: Int
        if let tail = record.generatedTail {
            guard record.generalTail == nil, record.generalIndices == nil,
                  tail.end == turns.count, tail.modelID == model.id, tail.model == model.model else { return [] }
            count = tail.count
        } else {
            // This bound describes the old stored proof, not a limit on a new reply.
            guard let legacy = record.generalTail, legacy <= 6 else { return [] }
            count = legacy
        }
        guard count > 0, count <= turns.count else { return [] }
        let suffix = turns.indices.suffix(count)
        if let prior = record.generalIndices {
            guard prior.count <= 6, prior == Set(prior).sorted(), prior.allSatisfy(turns.indices.contains),
                  prior.suffix(count).elementsEqual(suffix) else { return [] }
        }
        let usable = suffix.reversed().prefix {
            let turn = turns[$0]
            return turn.scopeQuery == nil && turn.tasks == nil && turn.itemVersions == nil &&
                turn.updatedTaskIDs?.isEmpty != false
        }
        return Array(usable.reversed())
    }

    /// Home supplies complete user and assistant pairs. Guard both shape and
    /// source equality so no other optional-content policy can drop a record.
    static func droppingOldest(_ current: ModelContext) throws -> ModelContext {
        guard current.history.count >= 2, current.history[0].role == .user,
              current.history[1].role == .assistant,
              let reduced = current.discardingOldestOptionalContent(),
              reduced.history.count == current.history.count - 2,
              reduced.blocks.map(\.citation) == current.blocks.map(\.citation) else {
            throw ModelExecutionError.inputLimit
        }
        return reduced
    }
}
