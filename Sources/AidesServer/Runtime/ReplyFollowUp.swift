import AidesCore
import AidesExecution
import Foundation

/// Successful commits can schedule independent, non-recursive follow-ups.
actor ReplyFollowUp {
    private let gateway: ModelGateway
    private let registry: ComponentRegistry
    private var titles: [AttemptToken: Task<Void, Never>] = [:]
    private var idle: (AttemptToken, Task<Void, Never>)?

    init(gateway: ModelGateway, registry: ComponentRegistry) {
        self.gateway = gateway
        self.registry = registry
    }

    func interruptIdle() {
        idle?.1.cancel()
        idle = nil
    }

    func stop() {
        interruptIdle()
        for title in titles.values { title.cancel() }
    }

    func schedule(_ claim: ClaimedReply) async {
        guard !claim.isHomeResearch else { return }
        let snapshot = await gateway.store.snapshot()
        guard !Task.isCancelled, let index = try? claim.index(in: snapshot, status: .completed),
              snapshot.runs[index].editInquiry == nil, snapshot.context.requests[claim.run.id]?.usesPreferredName != true,
              let model = snapshot.app.models.first(where: { $0.id == claim.run.modelID }) else { return }
        if titles[claim.owner] == nil, let first = ChatTitleGeneration.source(for: claim, in: snapshot) {
            let plan = ContextPlan(purpose: .title, input: ChatTitleGeneration.context(for: first), trace: .init())
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            titles[claim.owner] = Task(priority: .utility) {
                defer { titles[claim.owner] = nil }
                try? await run(policy)
            }
        }
        if snapshot.refinementModelID != nil, snapshot.context.summaries[claim.run.id] != nil,
           snapshot.context.notes[claim.run.id] == nil {
            interruptIdle()
            idle = (claim.owner, Task(priority: .utility) {
                defer { if idle?.0 == claim.owner { idle = nil } }
                do {
                    try await Task.sleep(for: .seconds(2))
                    let current = await gateway.store.snapshot()
                    guard !Task.isCancelled, titles.isEmpty,
                          !current.runs.contains(where: { $0.status == .queued || $0.status == .running }),
                          let pass = LocalRefinement(claim.run.id, state: current) else { return }
                    let plan = ContextPlan(purpose: .extraction, input: pass.input, trace: .init())
                    try await run(.init(claim: claim, model: model, plan: plan, registry: registry, refinement: pass))
                } catch { /* Keep the extractive summary when the optional idle pass fails. */ }
            })
        }
    }

    private func run(_ policy: DispatchPolicy) async throws {
        let result = try await gateway.invoke(policy)
        try await gateway.store.update { state in
            guard state.receive(result, for: policy.claim.owner) else { return }
            state.revise()
            guard (try? policy.validate(state, verifyFiles: false)) != nil else { return }
            if let refinement = policy.refinement {
                refinement.apply(result.output.text, to: &state)
            } else if let title = ChatTitleGeneration.title(from: result.output.text,
                                                           approvedOpening: policy.plan.input.currentMessage.text),
                      let index = state.app.chats.firstIndex(where: { $0.id == policy.claim.chatID }) {
                let old = state.app.chats[index].title
                state.app.chats[index].applyAutomaticTitle(title, firstMessageID: policy.claim.origin)
                if old != state.app.chats[index].title {
                    state.context.titleChange = (state.app.revision, policy.claim.chatID, policy.claim.origin)
                }
            }
        }
    }
}
