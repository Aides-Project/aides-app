import AidesCore
import AidesExecution
import Foundation

/// Only previously retained, generated turns can become local context.
/// A gap, an old receipt or an unverified source ends the usable suffix.
enum HomeReplyHistory {
    static let limit = 6

    static func indices(_ record: HomeAgentLedger.Conversation) -> [Int] {
        guard let count = record.generalTail, (1...limit).contains(count),
              count <= record.value.turns.count, record.value.itemVersion == nil,
              record.lastWasDraft != true else { return [] }
        let turns = record.value.turns
        let suffix = turns.indices.suffix(count)
        if let prior = record.generalIndices {
            guard prior.count <= limit, prior == Set(prior).sorted(), prior.allSatisfy(turns.indices.contains),
                  prior.suffix(count).elementsEqual(suffix) else { return [] }
        }
        let usable = suffix.reversed().prefix {
            let turn = turns[$0]
            return turn.tasks == nil && turn.itemVersions == nil && turn.updatedTaskIDs?.isEmpty != false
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
