import AidesCore
import AidesExecution
import Foundation

/// Soft shares apply only to optional inputs. A turn may borrow all unused space.
/// MLX still measures the final rendered template, including images.
struct ContextBudget {
    let limit: Int
    let local: Bool

    init(model: ModelProfile, purpose: ContextPurpose) {
        local = model.kind.isLocal
        limit = purpose.inputLimit(contextLength: model.contextLength, local: local)
    }

    private enum Bucket: Int, CaseIterable {
        case recent, evidence, memory, methods
        var share: Int {
            switch self {
            case .recent, .evidence: 35
            case .memory: 20
            case .methods: 10
            }
        }
    }

    private static func cost(_ text: String) -> Int {
        ContextPurpose.estimatedCost(text)
    }

    /// An optional display format must never compete with approved evidence.
    /// Test the actual fitted request without reselecting any sources.
    func accommodates(_ input: ModelContext) -> Bool {
        guard let text = try? input.reviewableText() else { return false }
        return Self.cost(text) + input.history.count * 16 + input.images.count * 1024 <= limit
    }

    func fit(_ input: ModelContext, blocks: [ContextBlock], scores: [String: Int],
             evidence: Set<String> = [], messages: Set<UUID> = [], lowerPriority: Set<UUID> = []) throws -> ModelContext {
        let required = blocks.filter { scores[$0.citation] == nil }
        let fixed = ModelContext(applicationInstructions: input.applicationInstructions, preference: input.preference,
            currentMessage: input.currentMessage, attachments: input.attachments)
            .including(required, localOnly: local, removalOrder: [])
        let available = max(0, limit - Self.cost(try fixed.reviewableText()) - 1024 * input.images.count)
        var usage: [Bucket: Int] = [.recent: input.history.reduce(0) { $0 + Self.cost($1.text) }]
        var removal: [String] = []
        var keep = Set<String>()
        var overflow = [(ContextBlock, Int)]()
        let optional = blocks.filter { scores[$0.citation] != nil }.sorted {
            (scores[$0.citation] ?? 0) > (scores[$1.citation] ?? 0)
        }
        for block in optional {
            let bucket: Bucket = switch block.kind {
            case .skill: .methods
            case .history, .memory: .memory
            default: .evidence
            }
            let cost = Self.cost(block.text) + Self.cost(block.label) + 60
            if evidence.contains(block.citation) || usage[bucket, default: 0] + cost <= available * bucket.share / 100 {
                usage[bucket, default: 0] += cost
                keep.insert(block.citation)
            } else { overflow.append((block, cost)) }
        }
        var history = input.history
        var remaining = available - usage.values.reduce(0, +)
        let demand = overflow.reduce(0) { $0 + $1.1 }
        while evidence.isEmpty && messages.isEmpty && lowerPriority.isEmpty &&
                history.count > 8 && remaining < demand && (usage[.recent] ?? 0) > available * Bucket.recent.share / 100 {
            let freed = history.prefix(2).reduce(0) { $0 + Self.cost($1.text) }
            history.removeFirst(2)
            remaining += freed
            usage[.recent, default: 0] -= freed
        }
        for (block, cost) in overflow where cost <= remaining {
            remaining -= cost
            keep.insert(block.citation)
        }
        removal = optional.reversed().filter { keep.contains($0.citation) }.map(\.citation)
        let chosen = blocks.filter { scores[$0.citation] == nil || keep.contains($0.citation) }
        var final = try ModelContext(applicationInstructions: input.applicationInstructions, preference: input.preference,
            history: history, currentMessage: input.currentMessage, attachments: input.attachments)
            .including(chosen, localOnly: local, removalOrder: removal)
            .prioritizing(citations: evidence, messages: messages, lowerPriority: lowerPriority).fittingRequestLimit()
        if !local || !evidence.isEmpty || !messages.isEmpty || !lowerPriority.isEmpty {
            while !accommodates(final) {
                guard let smaller = final.discardingOldestOptionalContent() else { throw ModelExecutionError.inputLimit }
                final = smaller
            }
        }
        return final
    }
}
