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

    static func summary(_ succeeded: Int) -> String {
        ccText("\(succeeded) of 2 document analyses completed", "已完成 \(succeeded) / 2 项文档分析")
    }

    var body: some View {
        if let event, event.workspaceID == workspace.currentWorkspaceID,
           event.taskID == task.id, event.status == task.status,
           task.isReply(in: event.chatID, to: event.originMessageID),
           let workers = event.workers, workers.map(\.ordinal) == [1, 2], workers[0].id != workers[1].id {
            let succeeded = workers.filter { $0.stage == .completed }.count
            let show = Binding(get: { disclosed ?? (succeeded != 2) }, set: { disclosed = $0 })
            DisclosureGroup(isExpanded: show) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(workers) { worker in
                        AgentAnalysisRow(worker: worker)
                    }
                }
                .padding(.vertical, 3)
            } label: {
                Label(Self.summary(succeeded), systemImage: "person.2")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .desktopUIFont(.callout)
            .onChange(of: event.attemptID) { _, _ in disclosed = nil }
            .onChange(of: workers.map(\.stage)) { _, _ in
                if succeeded == 2 { disclosed = false }
                else if workers.contains(where: { $0.stage == .failed || $0.stage == .timedOut }) {
                    disclosed = true
                }
            }
        }
    }
}

private struct AgentAnalysisRow: View {
    let worker: AnalysisWorkerProgress

    private var status: LocalizedText {
        switch worker.stage {
        case .queued: "Queued"
        case .analyzing: "Analyzing one document"
        case .completed: "Analysis ready"
        case .failed: "Analysis unavailable"
        case .timedOut: "Analysis timed out"
        case .cancelled: "Analysis stopped"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(ccText("Agent \(worker.ordinal) for document \(worker.ordinal)", "文档 \(worker.ordinal) 的助手 \(worker.ordinal)"))
                .desktopUIFont(.callout, weight: .medium)
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.text(status)).fixedSize(horizontal: false, vertical: true)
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
