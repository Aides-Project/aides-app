import AidesCore
import SwiftUI

/// A plan has exactly one owner, the authenticated progress row for its turn.
/// Neither a model-authored block nor an old archive can mint a second row.
struct ChatPlanBlock: View {
    let context: ChatBlockContext
    var body: some View { context.fallback }
}

extension OperationDetails {
    func belongsToAnswer(_ turn: ChatTurnIdentity, event: TaskProgress?) -> Bool {
        guard let event, event.isResult(for: turn), let result = ChatResultIdentity(event, turn: turn),
              sequence == result.sequence else { return false }
        // Component approvals have a task receipt but no project plan.
        guard let plan else { return entries.isEmpty && event.operation == nil }
        return result.matches(plan) && plan.status == event.status
    }
}

extension OperationPlan {
    func matches(task: RunSummary, origin: UUID, workspace: UUID?, event: TaskProgress?,
                 page: OperationDetails, reviewing: Bool) -> Bool {
        guard task.isReply(in: chatID, to: origin), taskID == task.id,
              originMessageID == origin, workspaceID == workspace, status == task.status,
              sequence > 0, sequence == page.sequence, !steps.isEmpty, steps.count <= 8,
              Set(steps.map(\.id)).count == steps.count, page.componentReview == nil else { return false }
        if let event {
            guard event.workspaceID == workspaceID, event.chatID == chatID, event.taskID == taskID,
                  event.originMessageID == origin, event.attemptID == attemptID,
                  event.sequence == sequence, event.status == status else { return false }
        }
        var canHaveReceipt = true
        for step in steps {
            guard canHaveReceipt || step.status == nil else { return false }
            canHaveReceipt = step.status == .verified
        }
        guard status != .completed || canHaveReceipt else { return false }
        return reviewing ? matchesReceipts(page) : page.entries.isEmpty
    }

    func matchesReceipts(_ page: OperationDetails) -> Bool {
        let recorded = steps.prefix { $0.status != nil }
        return sequence == page.sequence && recorded.count == page.entries.count &&
            zip(recorded, page.entries).allSatisfy { step, item in
                step.id == item.id && step.action == item.action &&
                    item.status == step.status && item.sequence == sequence
            }
    }
}

enum PlanStage: Equatable {
    case planned, pending, approved, dispatched, verified, skipped, denied, failed, unknown

    init(_ step: OperationPlan.Step, run: WorkStatus) {
        switch step.status {
        case nil: self = run.isTerminal ? .skipped : .planned
        case .pending: self = .pending
        case .approved: self = .approved
        case .dispatched: self = run == .running ? .dispatched : .unknown
        case .verified: self = .verified
        case .denied: self = .denied
        case .failed: self = .failed
        case .unknown: self = .unknown
        }
    }

    // A waiting report may have been sent but not checked yet. Only an
    // unknown receipt confirms the host could not verify the result.
    static func reportNotice(_ step: OperationPlan.Step, run: WorkStatus) -> String? {
        guard run == .waiting, step.action == .createReport else { return nil }
        switch step.status {
        case .dispatched:
            return ccText("Report creation was interrupted. Check the result in task details before trying again.",
                          "创建报告时中断，结果待核验。请先查看任务详情，再决定是否重试。")
        case .unknown:
            return ccText("Aides couldn’t verify the original report and didn’t create another copy. Check the target folder and task details.",
                          "未能核实原报告，Aides 没有重新创建。请核对目标文件夹和任务详情。")
        default: return nil
        }
    }

    var title: LocalizedText {
        switch self {
        case .planned: "Planned"
        case .pending: "Pending approval"
        case .approved: "Approved"
        case .dispatched: "In progress"
        case .verified: "Verified"
        case .skipped: "Skipped"
        case .denied: "Denied"
        case .failed: "Failed"
        case .unknown: "Result unknown"
        }
    }

    var symbol: String {
        switch self {
        case .planned: "circle"
        case .pending: "pause.circle"
        case .approved: "checkmark.shield"
        case .dispatched: "clock"
        case .verified: "checkmark.circle"
        case .skipped: "minus.circle"
        case .denied: "nosign"
        case .failed: "exclamationmark.triangle"
        case .unknown: "questionmark.circle"
        }
    }
}

/// This is a count of verified operation receipts, never the count of
/// documents examined (TaskProgress.verified) or of model-proposed steps.
struct PlanProgress {
    let verified: Int
    let total: Int
    let current: OperationPlan.Step?
    let finalReplyLimited: Bool
    let checkExit: Int32?
    let reportVerified: Bool

    init(_ plan: OperationPlan) {
        let prefix = plan.steps.prefix { $0.status == .verified }
        verified = prefix.count
        total = plan.steps.count
        finalReplyLimited = plan.status == .failed && plan.finalReplyLimited == true && total > 0 && verified == total
        // Only interpret known, fully receipted plans. Verification alone
        // never means the check passed. Older hosts may omit its exit code.
        let actions = finalReplyLimited ? plan.steps.map(\.action) : []
        reportVerified = actions == [.inspect, .validate, .createReport, .verifyReport]
        checkExit = (reportVerified || actions == [.inspect, .validate]) ? plan.steps[1].exitCode : nil
        current = plan.status.isTerminal ? nil : plan.steps.dropFirst(prefix.count).first
    }
}

struct TaskOperationPlan: View {
    @Environment(\.desktopPalette) private var palette
    @ViewState private var expanded = true
    let plan: OperationPlan

    var body: some View {
        let progress = PlanProgress(plan)
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "checklist").frame(width: 16).accessibilityHidden(true)
                    Text(L10n.text("Task plan")).fontWeight(.medium)
                        .foregroundStyle(palette.text.color)
                    Spacer(minLength: 0)
                    Text(verbatim: "\(progress.verified) / \(progress.total)")
                        .monospacedDigit().fixedSize()
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .desktopUIFont(.caption2).accessibilityHidden(true)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("task-plan-disclosure")
            .accessibilityLabel(L10n.text("Task plan"))
            .accessibilityValue(ccText("\(progress.verified) of \(progress.total) steps verified",
                                       "已核验 \(progress.verified) 项，共 \(progress.total) 项"))
            .accessibilityHint(expanded ? L10n.text("Hide steps") : L10n.text("Show steps"))
            if progress.finalReplyLimited {
                Text(receiptSummary(progress)).fontWeight(.medium)
                Text(ccText("The final reply reached its length limit. Review the results in Task operation details. No need to repeat the actions.",
                            "最终答复达到了长度上限。可在“任务操作详情”中查看结果，无需重复执行。"))
                    .accessibilityIdentifier("verified-operations-reply-limited")
            }
            if expanded {
                ForEach(plan.steps) { step in
                    row(step, current: step.id == progress.current?.id)
                }
            } else if let step = progress.current {
                // Even a previously collapsed plan must expose a new decision.
                row(step, current: true)
            }
        }
        .desktopUIFont(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func receiptSummary(_ progress: PlanProgress) -> String {
        var facts = [String]()
        if let exit = progress.checkExit {
            facts.append(exit == 0 ? ccText("Check passed (exit code 0)", "检查通过（退出码 0）")
                                   : ccText("Check failed (exit code \(exit))", "检查未通过（退出码 \(exit)）"))
        }
        if progress.reportVerified { facts.append(ccText("Report created and verified", "已创建并核验报告")) }
        return facts.isEmpty ? ccText("All operation results verified", "所有操作结果均已核验") : facts.joined(separator: " · ")
    }

    private func row(_ step: OperationPlan.Step, current: Bool) -> some View {
        let stage = PlanStage(step, run: plan.status)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: stage.symbol).frame(width: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text(step.action.label))
                    .fontWeight(current ? .medium : .regular).foregroundStyle(palette.text.color)
                if let notice = PlanStage.reportNotice(step, run: plan.status) {
                    Text(verbatim: notice).desktopUIFont(.caption)
                } else {
                    Text(L10n.text(stage.title)).desktopUIFont(.caption)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("task-plan-" + step.action.rawValue)
    }
}
