import AidesCore
import AidesExecution
import Foundation
import Vapor

/// A user turn can see one exact item or the highest ranked, still visible
/// overview. It cannot address a chat, steer a task or authorize an operation.
private struct HomeReplyPlan: Sendable {
    let action: HomeAgentAction
    let device: UUID
    let question: String
    let conversation: HomeAgentConversation
    let facts: [HomeAgentItem]
    let total: Int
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
                  prior.value.itemVersion == action.version, snapshot.conversations.contains(prior.value) else {
                throw Abort(.conflict)
            }
            conversation = prior.value
        } else {
            var draft = HomeAgentConversation(id: id)
            draft.itemID = action.itemID
            draft.itemVersion = action.version
            conversation = draft
        }
        if let itemID = action.itemID {
            guard let source = snapshot.items.first(where: { $0.id == itemID && $0.version == action.version }) else {
                throw Abort(.conflict)
            }
            facts = [source]
            total = 1
        } else {
            facts = Array(snapshot.items.prefix(3))
            total = snapshot.items.count
        }
    }

    func check(_ state: ServerState, now: Date) throws {
        let current = try Self(action, in: state, device: device, now: now)
        guard current.settingsVersion == settingsVersion, current.conversation == conversation,
              current.model?.id == model?.id, current.model?.model == model?.model,
              current.total == total, current.facts.map(\.version) == facts.map(\.version) else {
            throw Abort(.conflict, reason: "The workspace changed. Check Home before continuing.")
        }
    }

    func explanation(_ item: HomeAgentItem, labelsAllowed: Bool) -> String {
        let labels = item.sourceNames.prefix(3).joined(separator: chinese ? "、" : ", ")
        let names = !labelsAllowed || labels.isEmpty ? "" : " (\(labels))"
        switch item.kind {
        case .meeting:
            guard let date = item.eventDate else { break }
            let time = ISO8601DateFormatter().string(from: date)
            return chinese ? "关联日程已提前到 \(time)。任务仍在等你决定，请先打开原审批。"
                : "The linked event moved up to \(time). Open the original approval to review the pending decision."
        case .approval:
            return chinese ? "有一项操作等你确认。请打开原审批核对内容，确认前不会执行。"
                : "An operation needs your decision. Open its approval to check what would change."
        case .connection:
            return chinese ? "\(item.count) 项自动化\(names)共用的连接需要重新授权。先检查连接，再核对各项是否恢复。"
                : "\(item.count) automations\(names) need the same connection authorized again. Check that connection, then verify each automation."
        case .automation:
            return chinese ? "自动化需要你介入，请查看原活动的执行记录。"
                : "An automation needs attention. Open the original activity to check its execution record."
        case .waiting: break
        }
        return chinese ? "任务正在等待处理。请打开原任务核对下一步。"
            : "A task is waiting for input. Open the original task to check its next step."
    }

    func summary(labelsAllowed: Bool) -> String {
        if action.itemID != nil, let item = facts.first { return explanation(item, labelsAllowed: labelsAllowed) }
        if total == 0 {
            return chinese ? "当前有 0 项待你处理。" : "There are 0 items waiting for your input."
        }
        let intro = chinese ? "当前有 \(total) 项待处理。建议按以下顺序查看。" :
            "There are \(total) items to review. Start with the first one below."
        return ([intro] + facts.enumerated().map { "\($0.offset + 1). " + explanation($0.element, labelsAllowed: labelsAllowed) }).joined(separator: "\n")
    }

    func save(_ answer: String, in state: inout ServerState, now: Date) throws {
        try check(state, now: now)
        var ledger = try state.homeLedger(action, device: device)
        var record = HomeAgentLedger.Conversation(owner: device, value: conversation)
        if let index = ledger.conversations.firstIndex(where: { $0.value.id == conversation.id }) {
            record = ledger.conversations.remove(at: index)
        }
        record.value.turns.append(.init(question: question, answer: answer))
        record.sources.formUnion(facts.map(\.version))
        ledger.conversations.insert(record, at: 0)
        if let version = action.version { ledger.entries[version]?.read = true }
        state.homeAgent = ledger
        state.revise()
    }
}

extension AidesService {
    func homeReply(_ action: HomeAgentAction, device: UUID, now: Date) async throws -> HomeAgentSnapshot {
        let plan = try await HomeReplyPlan(action, in: store.snapshot(), device: device, now: now)
        var answer = plan.summary(labelsAllowed: true)
        if let model = plan.model {
            await homeCoordinator.interrupt()
            let history = plan.conversation.turns.suffix(6).map { (question: $0.question, answer: $0.answer) }
            do {
                let response = try await homeInference.reply(model: model, question: plan.question,
                    evidence: [plan.summary(labelsAllowed: false)], history: history, language: action.language ?? "en") {
                    try await plan.check(store.snapshot(), now: .now)
                }
                answer = response.text
            } catch is HomeInferenceError {
                // The authoritative status is still available without weights.
            } catch is ModelExecutionError {
                // A smaller model or an oversized question cannot authorize cloud fallback.
            } catch is MLXRuntimeError {}
        }
        try Task.checkCancellation()
        let result = answer
        try await store.update { state in
            try plan.save(result, in: &state, now: max(now, .now))
        }
        return try await homeSnapshot(device, now: max(now, .now))
    }
}
