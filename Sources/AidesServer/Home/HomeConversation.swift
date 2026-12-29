import AidesCore
import AidesExecution
import Foundation
import Vapor

private extension HomeListIntent {
    // nil leaves ordinary routing intact. Only answer one literal time
    // question about one supplied record. A different subject, another
    // action or an extra clause needs evidence of its own.
    func suppliedReceiptCoversQuestion(_ question: String) -> Bool? {
        guard !subject.ambiguous, !quoted, checksDeliveryEvidence else { return nil }
        let parts = question.lowercased().split { ".。;；\n?!？！".contains($0) }
        let scope = /\b(?:according to|based on|from) (?:this|the) receipt\b|(?:按|根据|依据)这份?回执/
        guard parts.dropFirst().contains(where: { $0.contains(scope) }),
              let cue = parts[0].firstMatch(of: /^(?:(?:the |this |my )?receipt\s+(?:says|reads|shows)\b|(?:我(?:手里)?的)?回执上?(?:写着|显示|注明))/)
        else { return nil }
        let record = String(parts[0][cue.range.upperBound...])
        let clock = /[0-9]{1,2}:[0-9]{2}/
        // A single timestamp in a compound statement may belong to a different event.
        guard parts.count == 2, !language.workspace, !record.contains(/[,，、&并且或]|\b(?:and|or)\b|以及/),
              record.matches(of: clock).count == 1 else { return false }
        let query = String(parts[1]).replacing(scope, with: "")
        let time = /\b(?:when|what time)(?: did| was| is)?\b|几点|什么时间/
        guard query.matches(of: time).count == 1 else { return false }
        func terms(_ text: String) -> [Substring] {
            text.replacing(/\b(?:delivered|arrived?)\b/, with: "delivery")
                .replacing(/\b(?:the|was|is|at)\b|已(?:经)?/, with: " ")
                .split { !$0.isLetter && !$0.isNumber }
        }
        let required = terms(query.replacing(time, with: " "))
        return required.count >= 2 && required == terms(record.replacing(clock, with: " "))
    }
}

/// A turn can see one bound item or a revalidated page of matching task
/// metadata. It cannot steer a task or authorize an operation.
struct HomeReplyPlan: Sendable {
    let action: HomeAgentAction
    let device: UUID
    let question: String
    let modelQuestion: String
    let conversation: HomeAgentConversation
    let page: HomeOverviewPage
    let settingsVersion: Int
    let sourceEpochs: [ContextScope: UUID]
    let model: ModelProfile?
    let chinese: Bool
    let requested: HomeTurnIntent
    private let suppliedReceipt: Bool
    let missingReceipt: Bool
    var standaloneExplanation: Bool { suppliedReceipt || requested.operation == .explanation }
    let writing: HomeWriting
    let draft: HomeAgentConversation.Turn?
    let generalIndices: [Int]
    let inspection: HomeReplyHistory.Inspection?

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
        let indices = conversation.turns.indices
        if let saved = prior?.generalIndices {
            // A malformed sparse list must not silently broaden the scope.
            generalIndices = saved.count <= 6 && saved.last == indices.last &&
                saved == Set(saved).sorted() && saved.allSatisfy(indices.contains) ? saved : []
        } else {
            generalIndices = Array(indices.suffix(min(6, max(0, prior?.generalTail ?? 0))))
        }
        if let itemID = action.itemID {
            guard snapshot.items.contains(where: { $0.id == itemID && $0.version == action.version }) else {
                throw Abort(.conflict)
            }
        }
        let turn = state.homeTurn(question, initial: conversation.turns.isEmpty)
            .resolvingFollowUp(in: conversation, question: question, prior: prior)
        let intent = turn.request
        requested = turn
        let coverage = action.itemID == nil && turn.writing == .none ? intent.suppliedReceiptCoversQuestion(question) : nil
        suppliedReceipt = coverage == true
        var candidate = coverage != nil ? HomeOverviewPage(.general) :
            state.homeOverviewPage(question: question, snapshot: snapshot, conversation: conversation,
                                   device: device, now: now, parsed: turn, confirmedRequery: action.scopeEdit != nil)
        var verification = coverage == false || (coverage == nil && turn.needsOutcomeEvidence(for: candidate))
        missingReceipt = verification && candidate.focus == .general
        if missingReceipt { candidate = .receiptGuidance() }
        // A short device answer completes the original request, but it
        // cannot revive an earlier draft or initiate a different action.
        // Only the now uniquely confirmed task may supply the evidence.
        if let index = prior?.pendingLookup, conversation.turns.indices.contains(index),
           candidate.refreshedSearch == index, candidate.originFilter == conversation.turns.count,
           candidate.totalMatches == 1, candidate.completeForModel, candidate.rows.count == 1,
           turn.writing == .none {
            let source = conversation.turns[index].question
            let original = state.homeTurn(source, initial: index == 0)
            verification = verification || original.needsOutcomeEvidence(for: candidate)
            writing = !verification && original.writing == .compose ? .compose : .none
            modelQuestion = writing == .compose ? source : question
        } else {
            writing = verification || candidate.focus == .change || intent.subject.ambiguous ||
                turn.operation == .explanation ? .none : turn.writing
            modelQuestion = question
        }
        var source = candidate
        var material: HomeAgentConversation.Turn?
        if writing == .revise, !HomeReplyHistory.freshTopic(question), prior?.lastWasDraft == true, let last = conversation.turns.last,
           last.updatedTaskIDs?.isEmpty != false {
            // Do not carry a draft over to a different task or a changed fact.
            if action.itemID == nil, !intent.quoted, candidate.focus == .general,
               last.itemVersions != nil || last.tasks != nil {
                let selection = max(last.itemVersions?.count ?? 0, last.tasks?.count ?? 0) > 1 ? "Compare them" : "That one"
                source = state.homeOverviewPage(question: selection, snapshot: snapshot,
                                                conversation: conversation, device: device, now: now)
            }
            let pins = source.rows.compactMap { $0.task?.reference }
            let versions = source.rows.compactMap { $0.item?.version }
            if pins == (last.tasks ?? []), versions == (last.itemVersions ?? []).filter({ !$0.isEmpty }) {
                material = last
            }
        }
        // A title, ordinal or bound notification can identify a task,
        // but the task's status cannot attest to an external side effect.
        source.needsExternalReceipt = writing == .none && (verification || intent.asksForExternalProof || turn.operation == .receipt) &&
            source.issue == nil && source.replyCount == nil && !source.rows.isEmpty && source.focus != .change
        var used: [UUID] = []
        for row in source.rows {
            if let task = row.task?.reference.taskID ?? row.item?.taskID { used.append(task) }
            if let version = row.item?.version, let hold = ledger.entries[version]?.hold {
                used.append(contentsOf: hold.related)
            }
        }
        sourceEpochs = state.homeSourceEpochs(used).merging(source.scopeEpochs) { _, latest in latest }
        page = source
        draft = material
        if page.focus == .general, writing == .none, !suppliedReceipt, turn.operation != .explanation,
           !HomeReplyHistory.freshTopic(question) {
            inspection = .init(question: question, conversation: conversation, indices: generalIndices)
        } else { inspection = nil }
    }

    var items: [String] { page.rows.map { $0.item?.version ?? "" } }
    var tasks: [HomeAgentTaskReference] { page.rows.compactMap { $0.task?.reference } }

    func check(_ state: ServerState, now: Date) throws {
        let current = try Self(action, in: state, device: device, now: now)
        guard current.settingsVersion == settingsVersion, current.sourceEpochs == sourceEpochs,
              current.draft == draft, current.generalIndices == generalIndices, current.conversation == conversation,
              current.writing == writing, current.modelQuestion == modelQuestion,
              current.model?.id == model?.id, current.model?.model == model?.model,
              current.page.focus == page.focus, current.page.hasMore == page.hasMore,
              current.page.scope == page.scope, current.page.issue == page.issue,
              current.page.devicePrompt == page.devicePrompt,
              current.page.verifiedOrigin == page.verifiedOrigin,
              current.page.attentionQuery == page.attentionQuery,
              current.page.restrictions == page.restrictions, current.page.needsExternalReceipt == page.needsExternalReceipt,
              current.page.totalMatches == page.totalMatches, current.page.firstDeadline == page.firstDeadline,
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
                    let response = try await inference.reply(model: model, question: modelQuestion,
                        evidence: page.lines(chinese: chinese, forModel: true), history: modelHistory,
                        historyIndices: writing == .none ? modelHistoryIndices : nil, inspection: inspection,
                        language: action.language ?? "en", drafting: writing != .none,
                        excludingSources: suppliedReceipt || (standaloneExplanation && requested.request.asksWithoutSources)) {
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

    func save(_ answer: String, in state: inout ServerState, now: Date, isDraft: Bool = false,
              generated: HomeInference.Answer? = nil) throws {
        guard !isDraft || supportsGeneration else { throw Abort(.conflict) }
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
        record.rememberAggregate(page, chinese: chinese, offsets: &state.context.homeRunOffsets)
        record.remember(page, question: question, independentText: standaloneExplanation)
        record.lastWasDraft = isDraft ? true : nil
        record.generalTail = nil
        record.generalIndices = nil
        if page.focus == .general, writing == .none, let generated, generated.text.trimmingCharacters(in: .whitespacesAndNewlines) == answer {
            let offered = modelHistoryIndices
            let used = generated.retainedIndices
            guard used.count == generated.retained, used == Set(used).sorted(),
                  used.allSatisfy(offered.indices.contains) else { throw Abort(.conflict) }
            let current = record.value.turns.count
            let kept = Array((used.map { offered[$0] } + [current]).suffix(6))
            let suffix = kept.reversed().enumerated().prefix { $0.element == current - $0.offset }.count
            record.generalTail = suffix
            if kept.count > suffix { record.generalIndices = kept }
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
        try await store.commitHomeReply(plan, text: result.text, isDraft: result.isDraft, generated: interpretation, now: now)
        return try await homeSnapshot(device, now: max(now, .now))
    }
}
