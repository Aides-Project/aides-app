import AidesCore
import Foundation

extension StateStore where State == ServerState {
    /// Keep the write closure private. Only these dedicated operations may
    /// propose an empty ordinary delta. A business transaction that calls a
    /// Home mutator internally must still follow the normal sync rules.
    private func updateHomeLedger<Value: Sendable>(
        _ edit: @Sendable (inout ServerState) throws -> Value
    ) throws -> Value {
        try update { state in
            let before = state.app.revision
            let result = try edit(&state)
            if state.app.revision == before + 1 {
                state.context.homeWriteRevision = state.app.revision
            }
            return result
        }
    }

    func commitHomeAction(_ action: HomeAgentAction, device: UUID, now: Date) throws {
        try updateHomeLedger { state in
            try state.applyHomeAction(action, device: device, now: now)
        }
    }

    func commitHomeReply(_ plan: HomeReplyPlan, text: String, isDraft: Bool,
                         generated: HomeInference.Answer?, now: Date) throws {
        try updateHomeLedger { state in
            try Task.checkCancellation()
            try plan.save(text, in: &state, now: max(now, .now), isDraft: isDraft, generated: generated)
        }
    }

    func commitHomeClaim(_ action: HomeAgentAction, device: UUID, now instant: Date?) throws -> HomeAgentClaim {
        try updateHomeLedger { state in
            var ledger = try state.homeLedger(action, device: device)
            // The host can sleep or queue behind another transaction between
            // preflight and admission. Sample the clock at the actual grant.
            let source = try state.homeSource(action, device: device, now: instant ?? .now)
            let admitted = instant ?? Date.now
            guard ledger.eligible(source, for: device, now: admitted) else { return .init(granted: false) }
            ledger.entries[source.version]?.deliveredTo = device
            ledger.entries[source.version]?.delivery = .claimed
            ledger.claims.append(admitted)
            state.homeAgent = ledger
            state.revise()
            return .init(granted: true)
        }
    }

    func commitHomeObservation(_ work: HomeObservation, result: HomeAssessment) throws {
        try updateHomeLedger { state in
            try Task.checkCancellation()
            try work.commit(result, in: &state, now: .now)
        }
    }

    func commitHomeTick(now: Date) throws {
        try updateHomeLedger { state in
            guard let due = state.homeAgent?.nextCheck, due <= now else { return }
            state.revise()
            state.reconcileHome(now: now, force: true)
        }
    }
}

extension ServerState {
    /// Called after revise() and prepareWorkspaceCommit(). These paths can
    /// also revoke a grant, expire a review, prune private display data or
    /// transition a task. Keep ordinary invalidation for every such write.
    /// The retention passes only remove entries and never replace them.
    func canAdvanceHomeRevision(after previous: ServerState) -> Bool {
        guard context.homeWriteRevision == app.revision,
              context.transitions?.revision != app.revision, context.titleChange?.revision != app.revision,
              context.followUpRevision != app.revision, context.replyRevision == previous.context.replyRevision,
              runs.count == previous.runs.count, contextRevision == previous.contextRevision,
              app.devices.map(\.id) == previous.app.devices.map(\.id), accounts == previous.accounts,
              context.chatCards.count == previous.context.chatCards.count,
              context.chatCards.allSatisfy({ previous.context.chatCards[$0.key]?.count == $0.value.count })
        else { return false }
        let old = previous.context
        return context.artifacts.count == old.artifacts.count && context.mail.count == old.mail.count
            && context.appleReviews.count == old.appleReviews.count
            && context.modelApprovals.count == old.modelApprovals.count
            && context.serviceLinks.count == old.serviceLinks.count
            && context.pageResults.count == old.pageResults.count
            && context.comparisonExports.count == old.comparisonExports.count
            && context.contactOffers.count == old.contactOffers.count
            && context.knowledgeFavorites.count == old.knowledgeFavorites.count
            && context.metImages.count == old.metImages.count
            && context.bloggerTiles.count == old.bloggerTiles.count
            && context.hubSpotCounters.hasSameLeases(as: old.hubSpotCounters)
    }
}
