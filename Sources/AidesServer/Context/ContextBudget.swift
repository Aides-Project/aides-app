import AidesCore
import AidesExecution
import Foundation

/// Soft shares apply only to optional inputs. A turn may borrow all unused space.
/// MLX still measures the final rendered template, including images.
struct ContextBudget {
    /// Narrow fitting only, never the approved recipient or the price ledger.
    /// Child planning tasks inherit this value for this exact model instance.
    struct LocalCeiling: Sendable {
        let id: UUID
        let variant: String
        let window: Int
    }
    @TaskLocal static var localCeiling: LocalCeiling?

    let limit: Int
    let local: Bool
    private let optionalLimit: Int

    init(model: ModelProfile, purpose: ContextPurpose, projectProposal: Bool = false) {
        local = model.kind.isLocal
        var length = model.contextLength
        if model.kind == .mlx, let ceiling = Self.localCeiling,
           ceiling.id == model.id, ceiling.variant == model.model {
            // A saved setting can outlive the catalog that validated it.
            // Explicit windows may exceed the default, not the installed limit.
            length = min(length ?? LocalModelVariant.defaultContextLength(maximum: ceiling.window), ceiling.window)
        }
        let standard = purpose.inputLimit(contextLength: length, local: local)
        guard model.kind == .chatGPT, model.hasCredential, model.connectionID != nil,
              model.endpoint == ChatGPTPlan.resource, let confirmed = model.contextLength else {
            limit = standard
            optionalLimit = standard
            return
        }
        // The account catalog already accounts for its usable percentage.
        // Reserve the appropriate response and protocol space exactly once.
        // Project proposals use the reply reserve even during planning.
        let reserve: ContextPurpose = projectProposal ? .reply : purpose
        let usable = reserve.subscriptionInputLimit(confirmedWindow: confirmed)
        optionalLimit = min(standard, usable)
        limit = purpose == .reply || purpose == .lookup ? usable : optionalLimit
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

    /// Shared with the model's per-frame estimate. This is not billed usage.
    static func estimatedInput(_ input: ModelContext) throws -> Int {
        try cost(input.reviewableText()) + input.history.count * 16 + input.images.count * 1024
    }

    /// An optional display format must never compete with approved evidence.
    /// Test the actual fitted request without reselecting any sources.
    func accommodates(_ input: ModelContext) -> Bool {
        guard let estimate = try? Self.estimatedInput(input) else { return false }
        return estimate <= limit
    }

    func fit(_ input: ModelContext, blocks: [ContextBlock], scores: [String: Int],
             evidence: Set<String> = [], messages: Set<UUID> = [], lowerPriority: Set<UUID> = [],
             readOrder: [String: Int] = [:],
             comparisonSources: [String: Set<SourceUse>] = [:]) throws -> ModelContext {
        let required = blocks.filter { scores[$0.citation] == nil }
        let fixed = ModelContext(applicationInstructions: input.applicationInstructions, preference: input.preference,
            currentMessage: input.currentMessage, attachments: input.attachments)
            .including(required, localOnly: local, removalOrder: [])
        // Additional space can preserve already approved required blocks and
        // the existing recent pairs. It never increases the allowance for
        // discovering or automatically selecting other material.
        let fixedCost = Self.cost(try fixed.reviewableText()) + 1024 * input.images.count
        let available = max(0, optionalLimit - fixedCost)
        var trimmed = 0
        var usage: [Bucket: Int] = [.recent: input.history.reduce(0) { $0 + Self.cost($1.text) }]
        var removal: [String] = []
        var keep = Set<String>()
        var overflow = [(ContextBlock, Int)]()
        let optional = blocks.filter { scores[$0.citation] != nil }.sorted {
            let left = readOrder[$0.citation] ?? 0
            let right = readOrder[$1.citation] ?? 0
            if left != right { return left > right }
            return (scores[$0.citation] ?? 0) > (scores[$1.citation] ?? 0)
        }
        var priority = evidence
        if local, !comparisonSources.isEmpty, priority.isEmpty, messages.isEmpty, lowerPriority.isEmpty {
            try Task.checkCancellation()
            let sides = Self.comparison(ordered: optional, sources: comparisonSources)
            if !sides.isEmpty, accommodates(fixed.including(required + sides, localOnly: true, removalOrder: [])) {
                priority.formUnion(sides.map(\.citation))
            }
        }
        // A new page can exceed its soft share. When several readings
        // compete, keep its leading block ahead of older optional material
        // if it fits on its own beside all mandatory originals.
        if priority.isEmpty, messages.isEmpty, lowerPriority.isEmpty,
           let newest = optional.first, let rank = readOrder[newest.citation],
           readOrder.values.contains(where: { $0 < rank }),
           accommodates(fixed.including(required + [newest], localOnly: local, removalOrder: [])) {
            priority.insert(newest.citation)
        }
        for block in optional {
            let bucket: Bucket = switch block.kind {
            case .skill: .methods
            case .history, .memory: .memory
            default: .evidence
            }
            let cost = Self.cost(block.text) + Self.cost(block.label) + 60
            if priority.contains(block.citation) || usage[bucket, default: 0] + cost <= available * bucket.share / 100 {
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
            trimmed += freed
            remaining += freed
            usage[.recent, default: 0] -= freed
        }
        for (block, cost) in overflow where cost <= remaining {
            remaining -= cost
            keep.insert(block.citation)
        }
        if trimmed > 0, trimmed <= max(0, limit - fixedCost) - available {
            history = input.history
        }
        // Only a receipt-ranked original can spend additional capacity.
        // Never grow automatic discovery just because the account is larger.
        if limit > optionalLimit, !readOrder.isEmpty {
            var extra = max(0, limit - fixedCost - available)
            if history.count == input.history.count { extra -= trimmed }
            remaining += extra
            for (block, cost) in overflow where readOrder[block.citation] != nil &&
                !keep.contains(block.citation) && cost <= remaining {
                remaining -= cost
                keep.insert(block.citation)
            }
        }
        removal = optional.reversed().filter { keep.contains($0.citation) }.map(\.citation)
        let chosen = blocks.filter { scores[$0.citation] == nil || keep.contains($0.citation) }
        var final = try ModelContext(applicationInstructions: input.applicationInstructions, preference: input.preference,
            history: history, currentMessage: input.currentMessage, attachments: input.attachments)
            .including(chosen, localOnly: local, removalOrder: removal)
            .prioritizing(citations: priority, messages: messages, lowerPriority: lowerPriority).fittingRequestLimit()
        // A comparison alone does not force estimated trims. The rendered
        // MLX template can often carry both originals and recent dialogue.
        if !local || !evidence.isEmpty || !messages.isEmpty || !lowerPriority.isEmpty {
            while historyExceedsLimit(final) || !accommodates(final) {
                try Task.checkCancellation()
                guard let smaller = final.discardingOldestOptionalContent() else { throw ModelExecutionError.inputLimit }
                final = smaller
            }
        }
        return final
    }

    /// Reviewable text includes each history message verbatim. Even the
    /// cheapest bytes (ASCII) cost half a unit, plus the existing role reserve.
    /// Skip repeated JSON rendering only when the history alone cannot fit.
    private func historyExceedsLimit(_ input: ModelContext) -> Bool {
        input.history.reduce(0) { $0 + $1.text.utf8.count / 2 + 16 } > limit
    }

    /// Only a document comparison with no competing optional source type.
    /// Protect the strongest already authorized hit per original, then let
    /// additional passages compete for unused space. Never invent a side.
    private static func comparison(ordered: [ContextBlock], sources: [String: Set<SourceUse>]) -> [ContextBlock] {
        var documents = Set<UUID>()
        var sides = [ContextBlock]()
        for block in ordered {
            guard block.kind == .reference, let uses = sources[block.citation], uses.count == 1,
                  case let .document(id, _, .excerpt)? = uses.first else { return [] }
            if documents.insert(id).inserted { sides.append(block) }
        }
        return sides.count > 1 ? sides : []
    }
}
