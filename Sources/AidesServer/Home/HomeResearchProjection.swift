import AidesCore
import Foundation
import Vapor

/// A narrow receipt view for the submitting device. It never grants Home
/// search, history, or model access to message-only context.
extension ServerState {
    func researchSummaries(for device: UUID) -> [HomeResearchSummary] {
        // A list refresh projects many reports. Group delegated cloud calls
        // at most once, and skip that scan entirely on older workspaces.
        var checks: [UUID: [ModelCallRecord]]?
        return context.homeResearchOffsets.reversed().compactMap { index in
            guard runs.indices.contains(index) else { return nil }
            let run = runs[index]
            guard let pin = context.requests[run.id], pin.homeResearch != nil, pin.deviceID == device else { return nil }
            if pin.comparisonConsent != nil, checks == nil {
                let rows = context.calls.values.lazy.filter { call in
                    call.subagent != nil && call.purpose == .lookup &&
                        context.requests[call.taskID]?.comparisonConsent != nil
                }
                checks = Dictionary(grouping: rows, by: \.taskID)
            }
            return try? researchRecord(run, pin: pin, checks: checks?[run.id] ?? []).summary
        }
    }

    func researchSummary(_ ref: HomeResearchReference, device: UUID) throws -> HomeResearchSummary {
        try researchRecord(ref, device: device).summary
    }

    func researchDetail(_ ref: HomeResearchReference, device: UUID) throws -> HomeResearchDetail {
        let entry = try researchRecord(ref, device: device)
        let question = entry.chat.messages[entry.input].text
        var answer: String?
        if entry.summary.status == .completed {
            let index = entry.input + 1
            guard entry.chat.messages.indices.contains(index) else { throw Abort(.conflict) }
            let output = entry.chat.messages[index]
            guard output.id == ref.taskID, output.role == .assistant, output.presentation == nil,
                  output.privateReplyExpiry == nil,
                  LocalImport.digest(Data(output.text.utf8)) == entry.grant.answerDigest else {
                throw Abort(.conflict)
            }
            answer = output.text
        }
        guard let pin = context.requests[ref.taskID] else { throw Abort(.notFound) }
        return .init(summary: entry.summary, question: question, answer: answer,
                     materials: try reviewedResearchMaterials(pin))
    }

    private struct Record {
        let summary: HomeResearchSummary
        let chat: Chat
        let input: Int
        let grant: HomeResearchGrant
    }

    /// A compact label only. Never treat it as the evidence or send it to a model.
    static func researchTitle(_ question: String) -> String {
        let prefix = question.prefix(108)
        guard prefix.endIndex != question.endIndex else { return question }
        if let space = prefix.suffix(32).lastIndex(where: \.isWhitespace) {
            return String(prefix[..<space]) + "…"
        }
        return String(prefix) + "…"
    }

    private func researchRecord(_ ref: HomeResearchReference, device: UUID) throws -> Record {
        try requirePairedDevice(device)
        guard workspaceID == ref.workspaceID, let offset = homeRunOffset(ref.taskID),
              runs[offset].submissionID == ref.requestID, let pin = context.requests[ref.taskID],
              pin.deviceID == device else { throw Abort(.notFound) }
        return try researchRecord(runs[offset], pin: pin)
    }

    private func researchRecord(_ run: Run, pin: ContextRequest, checks: [ModelCallRecord]? = nil) throws -> Record {
        guard homeAgent?.settings.enabled != false, let grant = pin.homeResearch,
              let request = run.submissionID, run.submissionDigest == grant.digest,
              researchSourceAvailable(pin), let chat = app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
              pin.accepts(try resolve(chat)), let accepted = try? run.acceptedInput(in: chat, request: pin),
              context.traces[run.id]?.restricted == true else { throw Abort(.notFound) }
        let call = grant.replyCallID.flatMap { context.calls[$0] }
        if let call {
            guard call.taskID == run.id, call.attemptID == pin.attemptID,
                  call.modelID == pin.modelID, call.purpose == .reply else { throw Abort(.conflict) }
        }
        if run.status == .completed {
            guard call?.dispatchedAt != nil, call?.receivedAt != nil, grant.answerDigest != nil,
                  context.traces[run.id]?.completedAtRevision != nil else { throw Abort(.conflict) }
        }
        let reference = HomeResearchReference(workspaceID: pin.scope.workspaceID, taskID: run.id, requestID: request)
        let delivery = researchDelivery(run.id, checks: checks)
        let summary = HomeResearchSummary(reference: reference, chatID: chat.id, chatTitle: chat.title,
            inputMessageID: run.inputMessageID, route: grant.route, contextRevision: pin.scope.revision,
            status: run.status, dispatched: delivery.requestsSent > 0, updatedAt: run.updatedAt,
            questionTitle: Self.researchTitle(accepted.message.text),
            outcomeUnknown: researchFailureReason(for: run, delivery: delivery) == .deliveryUnknown,
            subagents: grant.subagents, requestsSent: grant.subagents == nil ? nil : delivery.requestsSent)
        return Record(summary: summary, chat: chat, input: accepted.index, grant: grant)
    }
}

extension ServerState {
    /// Report what actually reached synthesis. A worker's words cannot stand in
    /// for a matching receipt and a completed journal entry on this attempt.
    func comparisonRecord(_ summary: HomeResearchSummary, ledger: TaskLedger) throws -> HomeComparisonRecord? {
        guard summary.status == .completed else { return nil }
        if summary.subagents == nil { return .direct }
        guard let pin = context.requests[summary.id], let attempt = pin.attemptID,
              let record = try ledger.summary(summary.id), record.display.status == .completed,
              record.display.taskID == summary.id, record.display.workspaceID == summary.reference.workspaceID,
              record.display.originMessageID == summary.inputMessageID, record.display.chatID == summary.chatID
        else { return nil }
        let checks = context.calls.values.filter {
            $0.taskID == summary.id && $0.attemptID == attempt && $0.purpose == .lookup &&
                $0.modelID == pin.modelID && $0.dispatchedAt != nil
        }
        if pin.requiresSeparateHomeChecks {
            // Never infer direct or solo from a missing planner. A fixed pair
            // must have been recorded on this attempt before synthesis.
            guard let rows = record.display.subagents,
                  HomeComparison.separateOutcome(rows, calls: checks) else { return nil }
        } else {
            guard let planner = checks.first(where: { $0.subagent?.researchSource == 0 }),
                  let decision = planner.researchResultDigest, planner.receivedAt != nil else { return nil }
            if decision == (try TaskBasis.fingerprint(["action": "solo"])) {
                return checks.count == 1 && record.display.subagents == nil ? .solo : nil
            }
        }
        guard record.subagentAttempt == attempt, let rows = record.display.subagents,
              rows.count == 2, Set(rows.compactMap(\.sourceOrdinal)) == [1, 2],
              SubagentProgress.valid(rows, status: .completed) else { return nil }
        let completed = rows.filter { $0.stage == .completed }
        for item in completed {
            guard checks.contains(where: {
                $0.subagent?.id == item.id && $0.subagent?.researchSource == item.sourceOrdinal &&
                    $0.receivedAt != nil && $0.researchResultDigest != nil
            }) else { return nil }
        }
        switch completed.count {
        case 0: return .noneReturned
        case 1: return completed.first?.sourceOrdinal == 1 ? .firstOnly : .secondOnly
        default: return .both
        }
    }
}
