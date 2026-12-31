import AidesCore
import SwiftUI

/// Only authenticated task progress owns worker UI. Unsolicited message
/// blocks, including a pasted status or old import, remain inert text.
struct ChatAgentsBlock: View {
    let context: ChatBlockContext
    var body: some View { context.fallback }
}

struct ChatAgentProgress: View {
    let workspace: Workspace
    let task: RunSummary
    let event: TaskProgress?
    @ViewState private var disclosed: Bool?

    static func choice(_ count: Int) -> String {
        switch count {
        case 1: L10n.text("Analyze with one agent")
        case 2: L10n.text("Analyze with two agents")
        default: L10n.text("Analyze with \(count) agents")
        }
    }

    static func summary(_ succeeded: Int, total: Int = 2) -> String {
        return L10n.plural("chatAgentProgress.completed", count: total, values: [succeeded.formatted(.number.locale(L10n.locale))])
    }

    static func summary(of workers: [AnalysisWorkerProgress]) -> String {
        let count = workers.filter { $0.stage == .completed }.count
        var status = [summary(count, total: workers.count)]
        for stage in [AnalysisWorkerProgress.Stage.failed, .timedOut, .cancelled] {
            let affected = workers.filter { $0.stage == stage }.count
            guard affected > 0 else { continue }
            switch stage {
            case .failed: status.append(L10n.text("\(affected) failed"))
            case .timedOut: status.append(L10n.text("\(affected) timed out"))
            case .cancelled: status.append(L10n.text("\(affected) cancelled"))
            default: break
            }
        }
        return status.joined(separator: L10n.text(", ", id: "summary.separator"))
    }

    static func title(_ worker: AnalysisWorkerProgress) -> String {
        let n = worker.ordinal
        switch worker.assignment {
        case .tableReview: return L10n.text("Document \(n) — Data review")
        case .textReview: return L10n.text("Document \(n) — Passage review")
        case .documentReview, nil: return L10n.text("Document \(n) — Evidence review")
        }
    }

    var body: some View {
        if let event, event.workspaceID == workspace.currentWorkspaceID,
           event.taskID == task.id, event.status == task.status,
           task.isReply(in: event.chatID, to: event.originMessageID),
           event.sequence > 0, event.attemptID != nil,
           let workers = event.workers, AnalysisWorkerProgress.valid(workers, status: task.status) {
            let show = Binding(get: { disclosed ?? workers.contains { $0.stage != .completed } },
                               set: { disclosed = $0 })
            DisclosureGroup(isExpanded: show) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(workers) { worker in
                        AgentAnalysisRow(worker: worker)
                    }
                }
                .padding(.vertical, 3)
            } label: {
                Label(Self.summary(of: workers), systemImage: "person.2")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .desktopUIFont(.callout)
            .accessibilityIdentifier("reply-document-workers")
            .onChange(of: event.attemptID) { _, _ in disclosed = nil }
        }
    }
}

private struct AgentAnalysisRow: View {
    let worker: AnalysisWorkerProgress

    private var status: String {
        switch worker.stage {
        case .queued: L10n.text("Queued")
        case .analyzing: L10n.text("Analyzing one document")
        case .completed: L10n.text("Analysis ready")
        case .failed: L10n.text("Analysis failed")
        case .timedOut: L10n.text("Analysis timed out")
        case .cancelled: L10n.text("Analysis cancelled")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: ChatAgentProgress.title(worker))
                .desktopUIFont(.callout, weight: .medium)
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: status)
                    .fixedSize(horizontal: false, vertical: true)
                if let began = worker.started {
                    if let end = worker.ended {
                        duration(began, end)
                    } else {
                        TimelineView(.periodic(from: .now, by: 1)) { duration(began, $0.date) }
                    }
                }
            }
            .desktopUIFont(.caption)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func duration(_ start: Date, _ end: Date) -> some View {
        Text(L10n.text("\(max(0, Int(end.timeIntervalSince(start))))s"))
            .monospacedDigit().fixedSize()
    }
}
