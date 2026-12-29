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
    let cancel: ((SubagentProgress) -> Void)?

    static func summary(_ agents: [SubagentProgress], replyRunning: Bool = false) -> String {
        let count = agents.count
        var parts = [ccText(count == 1 ? "1 subtask" : "\(count) subtasks", "\(count) 项子任务")]
        for stage in [SubagentProgress.Stage.running, .queued, .completed, .failed, .timedOut, .cancelled] {
            let n = agents.filter { $0.stage == stage }.count
            guard n > 0 else { continue }
            switch stage {
            case .running: parts.append(ccText("\(n) running", "\(n) 项进行中"))
            case .queued: parts.append(ccText("\(n) queued", "\(n) 项排队中"))
            case .completed: parts.append(ccText("\(n) completed", "\(n) 项完成"))
            case .failed: parts.append(ccText("\(n) failed", "\(n) 项失败"))
            case .timedOut: parts.append(ccText("\(n) timed out", "\(n) 项超时"))
            case .cancelled: parts.append(ccText("\(n) cancelled", "\(n) 项已取消"))
            }
        }
        let counts = parts.joined(separator: ccText(", ", "，"))
        guard replyRunning && agents.allSatisfy(\.isFinished) else { return counts }
        return counts + ccText(". Generating your reply…", "。正在生成回复…")
    }

    static func title(_ agent: SubagentProgress) -> String {
        let source = switch agent.source {
        case .message: ccText("Message", "本条消息")
        case .document: ccText("Document", "文档")
        case .component: ccText("Component", "组件")
        case .tasks: ccText("Tasks", "任务")
        case .notes: ccText("Notes", "笔记")
        }
        let route = agent.local ? ccText("Local", "本机") : ccText("Cloud", "云端")
        return "\(agent.ordinal). \(source)" + ccText(" (\(route))", "（\(route)）")
    }

    static func status(_ agent: SubagentProgress) -> String {
        let label = switch agent.stage {
        case .queued: L10n.text("Queued")
        case .running: L10n.text("In progress")
        case .completed: ccText("Completed", "已完成")
        case .failed: L10n.text("Failed")
        case .timedOut: ccText("Timed out", "已超时")
        case .cancelled: ccText("Cancelled", "已取消")
        }
        return ccText("Round \(agent.round), ", "第 \(agent.round) 轮，") + label
    }

    static func stopLabel(_ agent: SubagentProgress, stopping: Bool) -> String {
        stopping ? ccText("Stopping #\(agent.ordinal)…", "正在停止第 \(agent.ordinal) 项…")
                 : ccText("Stop #\(agent.ordinal)", "停止第 \(agent.ordinal) 项")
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
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            details(agent)
                            stop
                        }
                        .fixedSize()
                        VStack(alignment: .leading, spacing: 4) {
                            details(agent)
                            stop
                        }
                    }
                } else {
                    details(agent)
                }
            }
        }
        .padding(.leading, 18)
        .desktopUIFont(.callout)
        .accessibilityIdentifier("reply-subagents")
    }

    private func details(_ agent: SubagentProgress) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: Self.title(agent)).fontWeight(.medium)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: Self.status(agent))
                if let start = agent.started {
                    if let end = agent.ended {
                        duration(start, end)
                    } else {
                        TimelineView(.periodic(from: .now, by: 1)) { duration(start, $0.date) }
                    }
                }
            }
            .desktopUIFont(.caption)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func duration(_ start: Date, _ end: Date) -> some View {
        Text(L10n.text("\(max(0, Int(end.timeIntervalSince(start))))s"))
            .monospacedDigit().fixedSize()
    }
}
