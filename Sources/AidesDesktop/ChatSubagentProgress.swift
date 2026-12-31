import AidesCore
import SwiftUI

extension TaskProgress {
    /// Use only the host's progress snapshot for this turn. In particular a
    /// message block, a model's label or an old attempt cannot create controls.
    func validatedSubagents(for task: RunSummary) -> [SubagentProgress]? {
        guard let subagents, let attemptID, sequence > 0,
              task.id == taskID, task.status == status, task.inputMessageID == originMessageID,
              task.isReply(in: chatID, to: originMessageID),
              task.followUpAttemptID == nil || task.followUpAttemptID == attemptID,
              SubagentProgress.valid(subagents, status: status) else { return nil }
        return subagents
    }

    /// A sibling can finish between the click and delivery to MainActor.
    /// A new round, replacement claim or completed child invalidates the click.
    func cancellation(of agent: SubagentProgress, displayed: TaskProgress,
                      task: RunSummary, workspace: UUID?) -> SubagentCancellation? {
        guard status == .running, let attemptID, attemptID == displayed.attemptID,
              workspaceID == workspace, workspaceID == displayed.workspaceID,
              sequence >= displayed.sequence, !agent.isFinished,
              displayed.validatedSubagents(for: task)?.contains(agent) == true,
              validatedSubagents(for: task)?.contains(where: {
                  $0.id == agent.id && $0.round == agent.round && !$0.isFinished
              }) == true else { return nil }
        return SubagentCancellation(attemptID: attemptID, round: agent.round)
    }
}

/// The POST returns workspace state, but only the progress stream confirms
/// a child's outcome. Hold the stop button across that gap, even in other windows.
struct PendingSubagentStop: Hashable {
    let workspaceID: UUID
    let taskID: UUID
    let attemptID: UUID
    let childID: UUID
    let round: Int

    func isCurrent(in event: TaskProgress?) -> Bool {
        guard let event, event.status == .running, event.workspaceID == workspaceID,
              event.taskID == taskID, event.attemptID == attemptID else { return false }
        return event.subagents?.contains { $0.id == childID && $0.round == round && !$0.isFinished } == true
    }
}

struct ChatSubagentProgress: View {
    let agents: [SubagentProgress]
    var stopping: Set<UUID> = []
    var originalMessages = false
    let cancel: ((SubagentProgress) -> Void)?

    static func summary(_ agents: [SubagentProgress], replyRunning: Bool = false) -> String {
        let count = agents.count
        var parts = [L10n.plural("chatSubagentProgress.subtasks", count: count)]
        for stage in [SubagentProgress.Stage.running, .queued, .completed, .failed, .timedOut, .cancelled] {
            let n = agents.filter { $0.stage == stage }.count
            guard n > 0 else { continue }
            switch stage {
            case .running: parts.append(L10n.text("\(n) running"))
            case .queued: parts.append(L10n.text("\(n) queued"))
            case .completed: parts.append(L10n.text("\(n) completed"))
            case .failed: parts.append(L10n.text("\(n) failed"))
            case .timedOut: parts.append(L10n.text("\(n) timed out"))
            case .cancelled:
                let sent = agents.filter { $0.stage == .cancelled && $0.sentToCloud == true }.count
                if n > sent { parts.append(L10n.text("\(n - sent) cancelled")) }
                if sent > 0 { parts.append(L10n.text("stopped waiting for \(sent)")) }
            }
        }
        let counts = parts.joined(separator: L10n.text(", ", id: "summary.separator"))
        guard replyRunning && agents.allSatisfy(\.isFinished) else { return counts }
        return L10n.text("Generating your reply… ") + counts
    }

    static func title(_ agent: SubagentProgress, originalMessages: Bool = false) -> String {
        let route = agent.local ? L10n.text("Local", id: "chatSubagentProgress.local") : L10n.text("Cloud")
        // Assignment and source order are independent. Keep each source noun
        // and its number together even in a narrow, large-type transcript.
        if let index = agent.sourceOrdinal {
            switch agent.source {
            case .message:
                return L10n.text("Subtask \(agent.ordinal), material\u{00A0}\(index) in this message (\(route))")
            case .document:
                if originalMessages {
                    return L10n.text("Subtask \(agent.ordinal), original\u{00A0}S\(index) (\(route))")
                }
                return L10n.text("Subtask \(agent.ordinal), selected document\u{00A0}\(index) (\(route))")
            default: break
            }
        }
        let source = switch agent.source {
        case .message: L10n.text("Message", id: "chatSubagentProgress.message")
        case .document: L10n.text("Document")
        case .component: L10n.text("Component")
        case .tasks: L10n.text("Tasks")
        case .notes: L10n.text("Notes")
        }
        return L10n.text("Subtask \(agent.ordinal), \(source) (\(route))")
    }

    static func status(_ agent: SubagentProgress) -> String {
        let label = switch agent.stage {
        case .queued: L10n.text("Queued")
        case .running:
            switch agent.continuation {
            case .page: L10n.text("Checking the next page")
            case .followUp: L10n.text("Asking the model a follow-up")
            case nil: L10n.text("In progress")
            }
        case .completed: L10n.text("Completed")
        case .failed:
            switch agent.failure {
            case .unverified: L10n.text("Couldn’t verify the citation")
            case .missingSource: L10n.text("No material available")
            case .request: L10n.text("Request didn’t complete")
            case nil: L10n.text("Failed")
            }
        case .timedOut: L10n.text("Timed out")
        case .cancelled:
            agent.sentToCloud == true ? L10n.text("Stopped waiting") : L10n.text("Cancelled")
        }
        return L10n.text("Round \(agent.round), ") + label
    }

    static func stopNotice(_ agent: SubagentProgress, subscriptionOnly: Bool = false) -> String? {
        guard agent.stage == .cancelled, agent.sentToCloud == true else { return nil }
        if subscriptionOnly {
            return L10n.text("The host stopped waiting for this result. The request was already sent and may still count toward your subscription limit.")
        }
        return L10n.text("The host stopped waiting for this result. The request was already sent and may still count toward your plan’s usage limit or incur charges.")
    }

    static func stopLabel(_ agent: SubagentProgress, stopping: Bool) -> String {
        stopping ? L10n.text("Stopping #\(agent.ordinal)…")
                 : L10n.text("Stop #\(agent.ordinal)")
    }

    /// Per-worker totals come from the host ledger. They do not include
    /// other workers, planning or the main reply. A missing count is not 0.
    static func usage(_ agent: SubagentProgress) -> String? {
        guard agent.continuing, let calls = agent.modelCalls else { return nil }
        let input = agent.inputTokens.map(String.init) ?? L10n.text("unknown")
        let output = agent.outputTokens.map(String.init) ?? L10n.text("unknown")
        let count = L10n.plural("chatSubagentProgress.modelRequests", count: calls)
        let usage = count + "\n" + L10n.text("Tokens in \(input), out \(output)")
        guard !agent.local, calls > 0 else { return usage }
        return usage + "\n" + L10n.text("Actual charges or plan usage unknown")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(agents) { agent in
                if let cancel, !agent.isFinished {
                    let pending = stopping.contains(agent.id)
                    let stop = Button(Self.stopLabel(agent, stopping: pending)) { cancel(agent) }
                        .desktopLink()
                        .disabled(pending)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("stop-subagent-\(agent.ordinal)")
                    let stacked = VStack(alignment: .leading, spacing: 4) {
                        details(agent)
                        stop
                    }
                    if originalMessages || agent.continuing {
                        stacked
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                details(agent)
                                stop
                            }
                            .fixedSize()
                            stacked
                        }
                    }
                } else {
                    details(agent)
                }
            }
        }
        .padding(.leading, 18)
        .desktopUIFont(.callout)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reply-subagents")
    }

    private func details(_ agent: SubagentProgress) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: Self.title(agent, originalMessages: originalMessages)).fontWeight(.medium)
            Group {
                if let start = agent.started {
                    if let end = agent.ended {
                        timedStatus(agent, start, end)
                    } else {
                        TimelineView(.periodic(from: .now, by: 1)) { timedStatus(agent, start, $0.date) }
                    }
                } else {
                    Text(verbatim: Self.status(agent))
                }
            }
            .desktopUIFont(.caption)
            if let usage = Self.usage(agent) {
                Text(verbatim: usage)
                    .desktopUIFont(.caption)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("subagent-usage-\(agent.ordinal)")
            }
            if let notice = Self.stopNotice(agent, subscriptionOnly: originalMessages) {
                Text(verbatim: notice)
                    .desktopUIFont(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func timedStatus(_ agent: SubagentProgress, _ start: Date, _ end: Date) -> some View {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        let elapsed = L10n.text(" (\(seconds)s)")
        return Text(verbatim: Self.status(agent) + elapsed).monospacedDigit()
    }
}
