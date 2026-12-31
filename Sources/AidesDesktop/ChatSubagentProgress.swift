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
            case .cancelled:
                let sent = agents.filter { $0.stage == .cancelled && $0.sentToCloud == true }.count
                if n > sent { parts.append(ccText("\(n - sent) cancelled", "\(n - sent) 项已取消")) }
                if sent > 0 { parts.append(ccText("stopped waiting for \(sent)", "\(sent) 项已停止等待")) }
            }
        }
        let counts = parts.joined(separator: ccText(", ", "，"))
        guard replyRunning && agents.allSatisfy(\.isFinished) else { return counts }
        return ccText("Generating your reply… ", "正在生成回复… ") + counts
    }

    static func title(_ agent: SubagentProgress, originalMessages: Bool = false) -> String {
        let route = agent.local ? ccText("Local", "本机") : ccText("Cloud", "云端")
        // Assignment and source order are independent. Keep each source noun
        // and its number together even in a narrow, large-type transcript.
        if let index = agent.sourceOrdinal {
            switch agent.source {
            case .message:
                return ccText("Subtask \(agent.ordinal), material\u{00A0}\(index) in this message (\(route))",
                              "第 \(agent.ordinal) 项　本条消息中的材\u{2060}料\u{00A0}\(index)（\(route)）")
            case .document:
                if originalMessages {
                    return ccText("Subtask \(agent.ordinal), original\u{00A0}S\(index) (\(route))",
                                  "第 \(agent.ordinal) 项　原\u{2060}文\u{00A0}S\(index)（\(route)）")
                }
                return ccText("Subtask \(agent.ordinal), selected document\u{00A0}\(index) (\(route))",
                              "第 \(agent.ordinal) 项　所选文\u{2060}档\u{00A0}\(index)（\(route)）")
            default: break
            }
        }
        let source = switch agent.source {
        case .message: ccText("Message", "本条消息")
        case .document: ccText("Document", "文档")
        case .component: ccText("Component", "组件")
        case .tasks: ccText("Tasks", "任务")
        case .notes: ccText("Notes", "笔记")
        }
        return ccText("Subtask \(agent.ordinal), \(source) (\(route))", "第 \(agent.ordinal) 项　\(source)（\(route)）")
    }

    static func status(_ agent: SubagentProgress) -> String {
        let label = switch agent.stage {
        case .queued: L10n.text("Queued")
        case .running:
            switch agent.continuation {
            case .page: ccText("Checking the next page", "正在核对下一页")
            case .followUp: ccText("Asking the model a follow-up", "正在向模型追问")
            case nil: L10n.text("In progress")
            }
        case .completed: ccText("Completed", "已完成")
        case .failed:
            switch agent.failure {
            case .unverified: ccText("Couldn’t verify the citation", "引文未能核实")
            case .missingSource: ccText("No material available", "没有可用材料")
            case .request: ccText("Request didn’t complete", "请求未完成")
            case nil: L10n.text("Failed")
            }
        case .timedOut: ccText("Timed out", "已超时")
        case .cancelled:
            agent.sentToCloud == true ? ccText("Stopped waiting", "已停止等待") : ccText("Cancelled", "已取消")
        }
        return ccText("Round \(agent.round), ", "第 \(agent.round) 轮，") + label
    }

    static func stopNotice(_ agent: SubagentProgress, subscriptionOnly: Bool = false) -> String? {
        guard agent.stage == .cancelled, agent.sentToCloud == true else { return nil }
        if subscriptionOnly {
            return ccText(
                "The host stopped waiting for this result. The request was already sent and may still count toward your subscription limit.",
                "主机已停止等待此项结果。已发出的请求仍可能占用订阅额度。")
        }
        return ccText(
            "The host stopped waiting for this result. The request was already sent and may still count toward your plan’s usage limit or incur charges.",
            "主机已停止等待此项结果。请求已发出，仍可能占用额度或产生费用。")
    }

    static func stopLabel(_ agent: SubagentProgress, stopping: Bool) -> String {
        stopping ? ccText("Stopping #\(agent.ordinal)…", "正在停止第 \(agent.ordinal) 项…")
                 : ccText("Stop #\(agent.ordinal)", "停止第 \(agent.ordinal) 项")
    }

    /// Per-worker totals come from the host ledger. They do not include
    /// other workers, planning or the main reply. A missing count is not 0.
    static func usage(_ agent: SubagentProgress) -> String? {
        guard agent.continuing, let calls = agent.modelCalls else { return nil }
        let input = agent.inputTokens.map(String.init) ?? ccText("unknown", "未知")
        let output = agent.outputTokens.map(String.init) ?? ccText("unknown", "未知")
        let count = ccText(calls == 1 ? "1 model request" : "\(calls) model requests", "累计请求模型 \(calls) 次")
        let usage = count + "\n" + ccText("Tokens in \(input), out \(output)", "词元输入 \(input)，输出 \(output)")
        guard !agent.local, calls > 0 else { return usage }
        return usage + "\n" + ccText("Actual charges or plan usage unknown", "实际费用或额度扣减未知")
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
        let elapsed = ccText(" (\(seconds)s)", "（用\u{2060}时\u{00A0}\(seconds)\u{00A0}秒）")
        return Text(verbatim: Self.status(agent) + elapsed).monospacedDigit()
    }
}
