import AidesCore
import AidesExecution
import Foundation
import Vapor

/// Free-form text is model input only. Workspace evidence is available
/// exclusively through a selected current item or a confirmed control.
struct HomeReplyPlan: Sendable {
    let action: HomeAgentAction
    let device: UUID
    let question: String
    let conversation: HomeAgentConversation
    let page: HomeOverviewPage
    let settingsVersion: Int
    let sourceEpochs: [ContextScope: UUID]
    let model: ModelProfile?
    let chinese: Bool
    let modelHistoryIndices: [Int]

    var supportsGeneration: Bool { page.focus != .progress }

    var modelHistory: [(question: String, answer: String)] {
        modelHistoryIndices.map { index in
            let turn = conversation.turns[index]
            return (turn.question, turn.answer)
        }
    }

    init(_ action: HomeAgentAction, in state: ServerState, device: UUID, now: Date) throws {
        let ledger = try state.homeLedger(action, device: device)
        guard action.inputPolicyVersion == AppState.currentInputPolicy, ledger.settings.enabled, action.action == .ask, let id = action.conversationID,
              action.task == nil, action.settings == nil, action.until == nil,
              (action.itemID == nil) == (action.version == nil) else { throw Abort(.badRequest) }
        self.action = action
        self.device = device
        chinese = action.language?.lowercased().hasPrefix("zh") == true
        settingsVersion = ledger.settings.version
        model = HomeInference.profile(ledger.settings.modelID, in: state.app)
        let snapshot = try state.homeSnapshot(for: device, now: now, conversationID: id)
        let prior = ledger.conversations.first(where: { $0.value.id == id })
        if let prior {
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
        let source: HomeOverviewPage
        if let query = action.scopeQuery {
            guard action.itemID == nil, action.question == nil, action.scopeEdit == nil else {
                throw Abort(.badRequest)
            }
            switch query {
            case .start(let status, let revision):
                guard prior == nil, revision == snapshot.revision else { throw Abort(.conflict) }
                let filter = HomeSearchRestrictions(states: [status], recent: false, role: nil,
                                                    device: nil, assignedTarget: nil)
                let initial = HomeScopeCorrection.Edit(revision: revision, turn: 0,
                                                       origin: .unrestricted, target: .unrestricted)
                let display = HomeScopeCorrection(title: nil, statuses: [status], devices: [], initial: initial)
                guard filter.editable, let text = display.question(for: initial, chinese: chinese) else {
                    throw Abort(.badRequest)
                }
                question = text
                source = try state.homeReviewedPage(filter, device: device, now: now)
            case .more(let turn, let revision):
                guard let prior, revision == snapshot.revision, snapshot.nextScopeTurns?[id] == turn else {
                    throw Abort(.conflict)
                }
                question = chinese ? "显示下一页。" : "Show the next page."
                source = try state.homeNextPage(prior, device: device, now: now)
            }
        } else if let edit = action.scopeEdit {
            guard action.itemID == nil, action.question == nil, let list = prior?.editableList,
                  let old = list.cursor.restrictions, let offer = snapshot.scopeCorrections?[id],
                  let display = offer.question(for: edit, chinese: chinese) else { throw Abort(.conflict) }
            question = display
            source = try state.homeReviewedPage(offer.selected(edit), device: device, now: now,
                                                previous: (old, list.scope))
        } else {
            question = try AidesService.required(action.question ?? "", max: 4_096)
            if let itemID = action.itemID {
                guard let item = snapshot.items.first(where: { $0.id == itemID && $0.version == action.version })
                else { throw Abort(.conflict) }
                source = state.homeSelectedItem(item, device: device, now: now)
            } else {
                source = HomeOverviewPage(.general)
            }
        }
        modelHistoryIndices = source.focus == .general ? prior.map(HomeReplyHistory.indices) ?? [] : []
        var used: [UUID] = []
        for row in source.rows {
            if let task = row.task?.reference.taskID ?? row.item?.taskID { used.append(task) }
            if let version = row.item?.version, let hold = ledger.entries[version]?.hold {
                used.append(contentsOf: hold.related)
            }
        }
        sourceEpochs = state.homeSourceEpochs(used).merging(source.scopeEpochs) { _, latest in latest }
        page = source
    }

    func answer(interpretation: String?, capacityExceeded: Bool = false) -> String {
        if supportsGeneration, let text = interpretation?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty { return text }
        var lines = page.lines(chinese: chinese, forModel: false)
        if capacityExceeded {
            lines.append(chinese ? "本地模型无法容纳本次输入。请缩短问题或缩小所选范围。" :
                "The input exceeds the local model’s capacity. Shorten the request or narrow your selection.")
        } else if lines.isEmpty {
            lines.append(chinese ? "本地模型当前不可用。请在主页设置中检查所选模型。" :
                "The local model is unavailable. Check the model selected in Home settings.")
        }
        return lines.joined(separator: "\n")
    }

    var items: [String] { page.rows.map { $0.item?.version ?? "" } }
    var tasks: [HomeAgentTaskReference] { page.rows.compactMap { $0.task?.reference } }

    func check(_ state: ServerState, now: Date) throws {
        let current = try Self(action, in: state, device: device, now: now)
        guard current.settingsVersion == settingsVersion, current.sourceEpochs == sourceEpochs,
              current.modelHistoryIndices == modelHistoryIndices, current.conversation == conversation,
              current.question == question,
              current.model?.id == model?.id, current.model?.model == model?.model,
              current.page.focus == page.focus, current.page.scope == page.scope,
              current.page.restrictions == page.restrictions, current.page.totalMatches == page.totalMatches,
              current.page.preceding == page.preceding,
              current.page.rows.map(\.item) == page.rows.map(\.item),
              current.page.rows.map(\.eventZone) == page.rows.map(\.eventZone),
              current.page.rows.map({ $0.task?.authorization }) == page.rows.map({ $0.task?.authorization }),
              current.items == items, current.tasks == tasks else {
            throw Abort(.conflict, reason: "The workspace changed. Check Home before continuing.")
        }
    }

    /// Observe source commits only while a local reply is in flight. Dispatch
    /// validation covers a write before registration, and save() covers the
    /// race between the last generated token and the actual workspace commit.
    func generate(using inference: HomeInference, model: ModelProfile, store: StateStore<ServerState>) async throws -> HomeInference.Answer {
        guard supportsGeneration else { throw HomeInferenceError.insufficientEvidence }
        return try await store.observingWrites { writes in
            try await withThrowingTaskGroup(of: HomeInference.Answer.self) { group in
                group.addTask {
                    for await _ in writes {
                        try Task.checkCancellation()
                        try await check(store.snapshot(), now: .now)
                    }
                    throw CancellationError()
                }
                group.addTask {
                    let response = try await inference.reply(model: model, question: question,
                        evidence: page.lines(chinese: chinese, forModel: true), history: modelHistory,
                        historyIndices: modelHistoryIndices, language: action.language ?? "en") {
                        try await check(store.snapshot(), now: .now)
                    }
                    return response
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw CancellationError() }
                try Task.checkCancellation()
                return result
            }
        }
    }

    func save(_ answer: String, in state: inout ServerState, now: Date,
              generated: HomeInference.Answer? = nil) throws {
        guard supportsGeneration || (generated == nil && answer == self.answer(interpretation: nil)) else {
            throw Abort(.conflict)
        }
        try check(state, now: now)
        var ledger = try state.homeLedger(action, device: device)
        var record = HomeAgentLedger.Conversation(owner: device, value: conversation)
        if let index = ledger.conversations.firstIndex(where: { $0.value.id == conversation.id }) {
            record = ledger.conversations.remove(at: index)
        }
        var turn = HomeAgentConversation.Turn(question: question, answer: answer)
        turn.scopeQuery = action.scopeQuery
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
        record.rememberAggregate(page, chinese: chinese, offsets: &state.context.homeRunOffsets)
        record.pendingLookup = nil
        record.pendingRestrictions = nil
        record.pendingSubset = nil
        record.pendingOrigin = nil
        record.previousList = nil
        record.overviewScope = page.scope
        record.overviewCursor = page.scope.map { _ in
            let index = record.value.turns.count
            return .init(search: page.preceding?.search ?? index, page: index,
                         shown: (page.preceding?.shown ?? 0) + page.rows.count, exceptions: false,
                         restrictions: page.restrictions, explicitList: true)
        }
        record.lastWasDraft = nil
        record.generalTail = nil
        record.generalIndices = nil
        if page.focus == .general, let generated {
            let count = generated.retained
            guard generated.text.trimmingCharacters(in: .whitespacesAndNewlines) == answer,
                  (0...modelHistoryIndices.count).contains(count),
                  generated.omitted == modelHistoryIndices.count - count,
                  generated.retainedIndices.elementsEqual(modelHistoryIndices.indices.suffix(count))
            else { throw Abort(.conflict) }
            record.generalTail = min(count + 1, HomeReplyHistory.limit)
            turn.omittedHistory = generated.omitted > 0 ? true : nil
        }
        record.value.turns.append(turn)
        ledger.conversations.insert(record, at: 0)
        // Only the client's explicit read/open acknowledges an item.
        // Referencing a version for evidence is not a reading receipt.
        state.homeAgent = ledger
        state.revise()
    }
}

extension AidesService {
    func homeReply(_ action: HomeAgentAction, device: UUID, now: Date) async throws -> HomeAgentSnapshot {
        let plan = try await HomeReplyPlan(action, in: store.snapshot(), device: device, now: now)
        var interpretation: HomeInference.Answer?
        var capacityExceeded = false
        if let model = plan.model, plan.supportsGeneration {
            await homeCoordinator.interrupt()
            do {
                interpretation = try await plan.generate(using: homeInference, model: model, store: store)
            } catch MLXRuntimeError.modelInUse, MLXRuntimeError.queueFull {
                // A preemption has no saved turn. Keep the question editable
                // on its original device and require an explicit retry.
                throw Abort(.tooManyRequests)
            } catch HomeInferenceError.timeout {
                throw Abort(.gatewayTimeout)
            } catch MLXRuntimeError.contextExceeded, ModelExecutionError.inputLimit, HomeInferenceError.insufficientEvidence {
                capacityExceeded = true
            } catch is HomeInferenceError {
                // The authoritative status is still available without weights.
            } catch is ModelExecutionError {
                // A smaller model or an oversized question cannot authorize cloud fallback.
            } catch is MLXRuntimeError {}
        }
        try Task.checkCancellation()
        let result = plan.answer(interpretation: interpretation?.text, capacityExceeded: capacityExceeded)
        try await store.commitHomeReply(plan, text: result, generated: interpretation, now: now)
        return try await homeSnapshot(device, now: max(now, .now))
    }
}
