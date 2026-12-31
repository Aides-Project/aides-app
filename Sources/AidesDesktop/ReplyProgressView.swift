import AidesCore
import SwiftUI

struct ReplyProgressView: View {
    struct Identity: Hashable { let taskID: UUID }

    let workspace: Workspace
    let task: RunSummary
    let origin: UUID
    let streaming: Bool
    let archived: Bool
    var turn: ChatTurnIdentity? = nil

    @Environment(\.desktopTypography) private var typography
    @ViewState private var archiveSummary: TaskProgress?
    @ViewState private var disclosureOverride: Bool?
    private var expanded: Bool { disclosureOverride ?? (task.status == .waiting || task.status == .failed) }
    @ViewState private var headline = ReplyHeadline()
    @ViewState private var history = ReplyHistory()
    @ViewState private var unavailable = false
    @ViewState private var retryID = 0

    private struct Request: Equatable {
        let session: ChatSession
        let sequence: Int
        let status: WorkStatus
        let origin: UUID
        let retryID: Int
        let summaryOnly: Bool
        let turn: ChatTurnIdentity?
    }

    private func verified(_ event: TaskProgress?) -> TaskProgress? {
        guard let event, event.belongs(to: task, workspace: workspace.currentWorkspaceID, origin: origin) else { return nil }
        if let turn, !event.isResult(for: turn) { return nil }
        return event
    }

    var body: some View {
        let session = ChatSession(workspace)
        let current = verified(workspace.taskProgress?[task.id])
        let resolved = current ?? (task.status.isTerminal ? verified(archiveSummary ?? history.events.last) : nil)
        let active = task.isPendingReply
        let edits = task.projectEditReview != nil && ChatPresentationMode.enabled
        let project = task.showsOperationDetails(editSummary: edits, event: resolved)
        let hasHistory = workspace.replyOrigins?[task.id] == origin
        // A restored workspace carries a compact origin index. Only a visible
        // result needs its terminal summary. Do not page through the journal
        // until the user actually expands the recorded steps.
        let restore = turn != nil && resolved == nil
        let request = (expanded || restore) && hasHistory ? session.map {
            Request(session: $0, sequence: current?.sequence ?? 0, status: task.status, origin: origin,
                    retryID: retryID, summaryOnly: !expanded, turn: turn)
        } : nil

        VStack(alignment: .leading, spacing: 6) {
            if active {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let elapsed = max(0, Int(tick.date.timeIntervalSince(task.updatedAt)))
                    if ReplyHeadline.showsSteps(task, event: current, now: tick.date) {
                        let display = verified(headline.current)
                        let shown = display?.attemptID == current?.attemptID && display?.hasStep == true ? display : current
                        HStack {
                            disclosure(current?.subagents == nil ? shown : current)
                            Spacer(minLength: 4)
                            timer(elapsed)
                            Button {
                                Task { await workspace.cancel(task.id) }
                            } label: {
                                Image(systemName: "stop.circle")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("Stop reply"))
                            .help(L10n.text("Stop reply"))
                            .disabled(workspace.isWorking || session == nil)
                        }
                    } else if !streaming {
                        HStack {
                            if task.status == .queued && elapsed >= 2 {
                                Text(L10n.text("Queued"))
                            } else {
                                ThinkingIndicator()
                            }
                            if elapsed >= 5 { timer(elapsed) }
                        }
                    }
                }
            } else if turn == nil, hasHistory {
                disclosure(resolved)
            } else if turn == nil, edits, task.status == .waiting || task.status == .failed || task.status == .cancelled {
                Text(task.projectEditReview == true
                     ? ccText("File changes awaiting review", "文件更改待确认") : fallbackTitle)
            }
            if let session {
                if restore {
                    if unavailable || !hasHistory {
                        retrySteps
                    } else {
                        ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Loading steps"))
                    }
                } else {
                    if turn == nil, edits, task.status != .completed {
                        ChatProjectEditSummary(workspace: workspace, task: task)
                    }
                    if project {
                        if turn != nil || expanded || !hasHistory || task.status == .waiting ||
                           (task.status == .running && resolved?.operation == .validate) {
                            ProjectOperationRow(workspace: workspace, task: task, origin: origin,
                                                event: resolved, archived: archived, turn: turn)
                        }
                    } else if !active && !edits {
                        ReplyRecovery(workspace: workspace, task: task, event: resolved, archived: archived)
                    }
                    ChatAgentProgress(workspace: workspace, task: task, event: resolved)
                    if turn != nil, hasHistory {
                        disclosure(resolved)
                    }
                    if expanded && hasHistory {
                        if let resolved, let agents = resolved.validatedSubagents(for: task) {
                            let stops = workspace.subagentStops.filter { $0.isCurrent(in: resolved) }
                            ChatSubagentProgress(agents: agents, stopping: Set(stops.map(\.childID))) { agent in
                                Task { await workspace.cancelSubagent(agent, displayed: resolved, session: session) }
                            }
                            .disabled(workspace.isWorking || archived)
                        }
                        if project && turn == nil {
                            DisclosureGroup(L10n.text("Recorded steps")) { steps }
                        } else {
                            steps
                        }
                    }
                }
            } else if expanded || turn != nil {
                Text(ccText("Connect to the workspace to check progress.", "请连接工作区以核对进度。"))
            }
        }
        .desktopUIFont(.callout)
        .foregroundStyle(DesktopSecondary())
        .padding(.top, turn != nil || (streaming && current?.hasStep != true) ? 0 : ChatReadingMetrics(typography).replyGap)
        .onChange(of: task.status) { _, _ in disclosureOverride = nil }
        .onChange(of: session) { _, _ in
            history = ReplyHistory()
            archiveSummary = nil
            unavailable = false
            headline = ReplyHeadline()
            disclosureOverride = nil
        }
        .task(id: current) {
            guard let current else { return }
            if let delay = headline.receive(current, now: .now) {
                do {
                    try await Task.sleep(for: .seconds(delay))
                    _ = headline.receive(current, now: .now)
                } catch {}
            }
        }
        .task(id: request) {
            if let request { await readHistory(request) }
        }
    }

    private func timer(_ seconds: Int) -> some View {
        Text(L10n.text("\(seconds)s")).monospacedDigit().fixedSize()
            .accessibilityLabel(L10n.text("Elapsed time in seconds: \(seconds)"))
    }

    static func coverage(_ event: TaskProgress) -> String {
        ccText("\(event.verified) checked, \(event.missing) missing",
               "已核对 \(event.verified) 项，缺少 \(event.missing) 项")
    }

    private func disclosure(_ event: TaskProgress?) -> some View {
        let title: String
        if task.researchFailure == RunSummary.researchOutcomeUnknown {
            title = L10n.text("Result unknown")
        } else if let agents = event?.validatedSubagents(for: task) {
            let summary = ChatSubagentProgress.summary(agents, replyRunning: task.status == .running)
            title = task.status == .running || task.status == .completed ? summary : fallbackTitle + ccText(". ", "。") + summary
        } else if task.projectEditReview == true {
            title = ccText("File changes awaiting review", "文件更改待确认")
        } else if turn != nil, task.hasOperations == true || event?.operation != nil || event?.workers?.isEmpty == false {
            title = L10n.text("Recorded steps")
        } else if task.status == .completed, task.hasOperations == true || event?.operation != nil {
            title = L10n.text("Task plan and results")
        } else if task.status == .completed, let final = event,
           final.verified > 0 || final.missing > 0 {
            title = Self.coverage(final)
        } else if task.status == .completed {
            title = L10n.text("Reply saved")
        } else {
            title = event.map { L10n.text($0.headline) } ?? fallbackTitle
        }
        return Button {
            disclosureOverride = !expanded
        } label: {
            HStack(spacing: 5) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .desktopUIFont(.caption2)
                    .frame(width: 13)
                    .accessibilityHidden(true)
                Text(title)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }.contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(L10n.text("Reply steps"))
        .accessibilityIdentifier("reply-plan")
        .accessibilityLabel(title)
        .accessibilityValue(expanded ? L10n.text("Hide steps") : L10n.text("Show steps"))
    }

    private var fallbackTitle: String {
        switch task.status {
        case .waiting: L10n.text("Reply interrupted")
        case .failed: L10n.text("Reply failed")
        case .cancelled: L10n.text("Reply stopped")
        default: L10n.text("Reply steps")
        }
    }

    @ViewBuilder private var retrySteps: some View {
        Text(ccText("Couldn’t load the steps.", "未能读取执行步骤。")).foregroundStyle(DesktopWarning())
        Button(task.researchFailure == nil ? L10n.text("Retry") : L10n.text("Reload details")) { retryID += 1 }
            .desktopLink()
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 6) {
            if history.truncated {
                Text(L10n.text("Earlier steps are no longer available."))
            }
            ForEach(history.activity) { activity in
                let step = activity.event
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(step.date.formatted(.dateTime.hour().minute().second().locale(L10n.locale))).monospacedDigit().fixedSize()
                    VStack(alignment: .leading, spacing: 3) {
                        if step.reason == .deliveryUnknown, task.researchFailure == RunSummary.researchOutcomeUnknown {
                            Text(L10n.text("Result unknown"))
                        } else {
                            Text(L10n.text(activity.title))
                        }
                        if let agents = activity.interruptedSubagents {
                            ChatSubagentProgress(agents: agents, cancel: nil)
                        }
                        if step.operation != nil && step.phase == .verified {
                            Label(L10n.text("Verified"), systemImage: "checkmark")
                        }
                        if step.hasStep && step.operation == nil && (step.verified > 0 || step.missing > 0) {
                            Text(verbatim: Self.coverage(step))
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if unavailable {
                retrySteps
            } else if history.events.isEmpty {
                ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Loading steps"))
            }
        }
        .desktopUIFont(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 6)
        .padding(.leading, 14)
    }

    private func readHistory(_ request: Request) async {
        unavailable = false
        do {
            var loaded = history
            while true {
                let page = try await workspace.replySteps(for: task.id, origin: origin, after: loaded.after)
                try Task.checkCancellation()
                guard request.session == ChatSession(workspace), let summary = verified(page.summary),
                      request.sequence == 0 || request.sequence == summary.sequence else {
                    throw ServerError.invalidResponse
                }
                try loaded.append(page, for: task, origin: origin, turn: request.turn)
                if let expected = archiveSummary, request.turn != nil, expected != summary {
                    throw ServerError.invalidResponse
                }
                if request.summaryOnly {
                    archiveSummary = summary
                    if !page.hasMore { history = loaded }
                    return
                }
                if page.reset || !page.hasMore { break }
            }
            history = loaded
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { unavailable = true }
        }
    }
}

struct ReplyRecovery: View {
    let workspace: Workspace
    let task: RunSummary
    let event: TaskProgress?
    let archived: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if task.hostRecovery == .resultUnknown {
                Text(ccText("The host action may have run. Check the target before making another request. Aides won’t repeat it.",
                            "主机上的操作可能已经执行。请先核对目标，再决定是否另发请求。Aides 不会重复执行。"))
                    .foregroundStyle(DesktopWarning())
                checkOutcome
            } else if task.hostRecovery == .receiptSaved {
                let mayContinue = task.status == .waiting && task.reselectForNewMessage == false &&
                    !archived && task.hasOperations != true && event?.requiresReview != true &&
                    event?.operation == nil
                if let code = task.hostExitCode {
                    if mayContinue {
                        Text(ccText("Terminal exit code \(code). Verify the result before continuing.",
                                    "终端退出码为 \(code)。请核实结果再继续。"))
                    } else {
                        Text(ccText("Terminal exit code \(code). Check the recorded result.",
                                    "终端退出码为 \(code)。请核对已记录的结果。"))
                            .accessibilityIdentifier("reply-recorded-result")
                    }
                } else if mayContinue {
                    Text(ccText("Check the recorded result before continuing. New actions require approval.",
                                "请先核实已记录的结果。继续后仍需审批新操作。"))
                } else {
                    Text(ccText("The host recorded a response. Check the target before making another request.",
                                "主机已记录回执。请核对目标，再决定是否另发请求。"))
                }
                if mayContinue {
                    if event?.unresolvedDelivery == true {
                        Text(ccText("The last model request may already count toward usage. Continuing may use another request.",
                                    "上次模型请求可能已计入用量。继续可能会再消耗一次请求。"))
                            .foregroundStyle(DesktopWarning())
                    }
                    retry
                }
                checkOutcome
            } else if let guidance = task.researchFailure {
                Text(L10n.error(guidance)).foregroundStyle(DesktopWarning())
                checkOutcome
            } else if task.hasOperations == true || event?.operation != nil {
                Text(L10n.text("Review the project settings before sending a new request."))
            } else if task.status == .waiting {
                if event?.unresolvedDelivery == true {
                    Text(ccText("Delivery is unconfirmed. This request may already count toward usage. Check the recorded outcome before making a new request.",
                                "尚未确认请求是否送达，可能已计入用量。请先核对结果，再决定是否另发请求。"))
                        .foregroundStyle(DesktopWarning())
                    checkOutcome
                } else if task.needsFreshMessage {
                    Text(ccText("The original authorization is missing. This reply can’t continue. Choose the model and sources again, then send a new message.",
                                "缺少原授权，这条回复无法继续。请在新消息中重新选择模型和来源后发送。"))
                        .accessibilityIdentifier("reply-new-message-required")
                } else if event?.requiresReview == true {
                    Text(L10n.text("Review your sources and send a new message to continue."))
                        .accessibilityIdentifier("reply-review-required")
                } else if !archived {
                    if task.hostRecovery == .approvalExpired {
                        Text(ccText("The pending action wasn’t sent. Continuing requires a new review.",
                                    "待审批的操作没有发出。继续后需要重新核对操作。"))
                    }
                    retry
                }
            } else if task.status == .failed {
                if task.error == RunSummary.reselectForNewMessage {
                    Text(ccText("This one-time selection has expired. You can’t retry this reply. Add the materials you need to a new message and send it.",
                                "这次选择已失效，无法重试这条回复。请在新消息中重新添加所需资料后发送。"))
                        .accessibilityIdentifier("reply-selection-expired")
                } else {
                    Text(L10n.text("Check the model and your connection, then send a new message."))
                }
            } else if task.status == .completed, (event?.missing ?? 0) > 0 {
                Text(L10n.text("Some evidence was missing. Check your sources or add the missing material."))
                    .accessibilityIdentifier("reply-evidence-missing")
            }
            if task.status == .failed || task.status == .waiting,
               workspace.state.models.contains(where: { $0.id == task.modelID && $0.kind == .chatGPT }) {
                Link(L10n.text("Manage ChatGPT plan usage"), destination: ChatGPTLinks.usage).desktopLink()
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .desktopUIFont(.callout)
        .desktopLink()
        .disabled(workspace.isWorking)
    }

    @ViewBuilder private var checkOutcome: some View {
        if let session = ChatSession(workspace) {
            Button(L10n.text("Check recorded outcome")) {
                Task { await workspace.refreshHandoff(session: session) }
            }
            if task.status == .waiting && !archived {
                Button(L10n.text("Cancel run")) {
                    Task {
                        guard ChatSession(workspace) == session,
                              workspace.taskProgress?[task.id] == event else { return }
                        await workspace.cancel(task.id)
                    }
                }
            }
        }
    }

    @ViewBuilder private var retry: some View {
        if workspace.state.models.contains(where: { $0.id == task.modelID && $0.needsMLXReplacement }) {
            let models = workspace.state.models.filter(\.supportsLocalFiles)
            if models.isEmpty {
                Text(L10n.text("Download a local model in Settings first."))
            } else {
                DesktopPicker(L10n.text("Choose MLX model"), selection: Binding<UUID?>(get: { nil }, set: { id in
                    guard let id else { return }
                    Task { await workspace.rebindReplyModel(task.id, to: id) }
                }), options: models.map { DesktopOption(Optional($0.id), $0.localPickerName) }, showsLabel: false)
                .accessibilityIdentifier("reply-rebind")
            }
        } else if workspace.replyOrigins == nil || event?.status == .waiting {
            Button(L10n.text("Continue reply")) {
                Task { await workspace.resume(task.id, after: event?.sequence) }
            }
            .accessibilityIdentifier("reply-retry")
        }
    }
}
