import AidesCore
import AidesExecution
import Foundation
import Vapor

/// A turn can see one bound item or a revalidated page of matching task
/// metadata. It cannot steer a task or authorize an operation.
struct HomeReplyPlan: Sendable {
    let action: HomeAgentAction
    let device: UUID
    let question: String
    let conversation: HomeAgentConversation
    let page: HomeOverviewPage
    let settingsVersion: Int
    let model: ModelProfile?
    let chinese: Bool

    init(_ action: HomeAgentAction, in state: ServerState, device: UUID, now: Date) throws {
        let ledger = try state.homeLedger(action, device: device)
        guard ledger.settings.enabled, let id = action.conversationID,
              (action.itemID == nil) == (action.version == nil) else { throw Abort(.badRequest) }
        question = try AidesService.required(action.question ?? "", max: 4_096)
        self.action = action
        self.device = device
        chinese = action.language?.lowercased().hasPrefix("zh") == true
        settingsVersion = ledger.settings.version
        model = HomeInference.profile(ledger.settings.modelID, in: state.app)
        let snapshot = try state.homeSnapshot(for: device, now: now)
        if let prior = ledger.conversations.first(where: { $0.value.id == id }) {
            guard prior.owner == device, !prior.value.archived, prior.value.itemID == action.itemID,
                  prior.value.itemVersion == action.version,
                  let visible = snapshot.conversations.first(where: { $0.id == id }) else {
                throw Abort(.conflict)
            }
            // Projected source pins are current. Retain the original pins
            // in the ledger so historical update markers survive a follow-up.
            conversation = visible
        } else {
            var draft = HomeAgentConversation(id: id)
            draft.itemID = action.itemID
            draft.itemVersion = action.version
            conversation = draft
        }
        if let itemID = action.itemID {
            guard snapshot.items.contains(where: { $0.id == itemID && $0.version == action.version }) else {
                throw Abort(.conflict)
            }
        }
        page = state.homeOverviewPage(question: question, snapshot: snapshot, conversation: conversation,
                                      device: device, now: now)
    }

    var items: [String] { page.rows.map { $0.item?.version ?? "" } }
    var tasks: [HomeAgentTaskReference] { page.rows.compactMap { $0.task?.reference } }

    func check(_ state: ServerState, now: Date) throws {
        let current = try Self(action, in: state, device: device, now: now)
        guard current.settingsVersion == settingsVersion, current.conversation == conversation,
              current.model?.id == model?.id, current.model?.model == model?.model,
              current.page.focus == page.focus, current.page.hasMore == page.hasMore,
              current.items == items, current.tasks == tasks else {
            throw Abort(.conflict, reason: "The workspace changed. Check Home before continuing.")
        }
    }

    func save(_ answer: String, in state: inout ServerState, now: Date) throws {
        try check(state, now: now)
        var ledger = try state.homeLedger(action, device: device)
        var record = HomeAgentLedger.Conversation(owner: device, value: conversation)
        if let index = ledger.conversations.firstIndex(where: { $0.value.id == conversation.id }) {
            record = ledger.conversations.remove(at: index)
        }
        var turn = HomeAgentConversation.Turn(question: question, answer: answer)
        if !tasks.isEmpty {
            turn.tasks = tasks
            var access = record.taskAccess ?? [:]
            for row in page.rows {
                guard let task = row.task else { continue }
                state.context.homeRunOffsets[task.reference.taskID] = task.offset
                access[task.reference.version] = task.authorization
            }
            record.taskAccess = access
        }
        let versions = items.filter { !$0.isEmpty }
        if !versions.isEmpty {
            turn.itemVersions = items
            record.sources.formUnion(versions)
        }
        record.value.turns.append(turn)
        ledger.conversations.insert(record, at: 0)
        if let version = action.version { ledger.entries[version]?.read = true }
        state.homeAgent = ledger
        state.revise()
    }
}

extension AidesService {
    func homeReply(_ action: HomeAgentAction, device: UUID, now: Date) async throws -> HomeAgentSnapshot {
        let plan = try await HomeReplyPlan(action, in: store.snapshot(), device: device, now: now)
        var interpretation: String?
        if let model = plan.model, plan.page.canAskModel(for: plan.question) {
            await homeCoordinator.interrupt()
            // Workspace facts never come from an older answer. Only free-form
            // conversation can reuse prior free-form dialogue.
            var history: [(question: String, answer: String)] = []
            if plan.page.focus == .general {
                for turn in plan.conversation.turns.suffix(6).reversed() {
                    guard turn.tasks == nil, turn.itemVersions == nil,
                          HomeOverviewQuery(turn.question).focus == .general else { break }
                    history.insert((turn.question, turn.answer), at: 0)
                }
            }
            do {
                let response = try await homeInference.reply(model: model, question: plan.question,
                    evidence: plan.page.lines(chinese: plan.chinese, forModel: true),
                    history: history, language: action.language ?? "en") {
                    try await plan.check(store.snapshot(), now: .now)
                }
                interpretation = response.text
            } catch is HomeInferenceError {
                // The authoritative status is still available without weights.
            } catch is ModelExecutionError {
                // A smaller model or an oversized question cannot authorize cloud fallback.
            } catch is MLXRuntimeError {}
        }
        try Task.checkCancellation()
        let result = plan.page.answer(chinese: plan.chinese, interpretation: interpretation)
        try await store.update { state in
            try plan.save(result, in: &state, now: max(now, .now))
        }
        return try await homeSnapshot(device, now: max(now, .now))
    }
}
