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
                     ? L10n.text("File changes awaiting review") : fallbackTitle)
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
                Text(L10n.text("Connect to the workspace to check progress."))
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
        L10n.text("\(event.verified) checked, \(event.missing) missing")
    }

    private func disclosure(_ event: TaskProgress?) -> some View {
        let title: String
        if task.researchFailure == RunSummary.researchOutcomeUnknown {
            title = L10n.text("Result unknown")
        } else if let agents = event?.validatedSubagents(for: task) {
            let summary = ChatSubagentProgress.summary(agents, replyRunning: task.status == .running)
            title = task.status == .running || task.status == .completed ? summary : fallbackTitle + L10n.text(". ") + summary
        } else if task.projectEditReview == true {
            title = L10n.text("File changes awaiting review")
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
                Image(systemName: expanded ? "chevron.down" : "chevron.forward")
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
        Text(L10n.text("Couldn’t load the steps.")).foregroundStyle(DesktopWarning())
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
                Text(L10n.text("The host action may have run. Check the target before making another request. Aides won’t repeat it."))
                    .foregroundStyle(DesktopWarning())
                checkOutcome
            } else if task.hostRecovery == .receiptSaved {
                let mayContinue = task.status == .waiting && task.reselectForNewMessage == false &&
                    !archived && task.hasOperations != true && event?.requiresReview != true &&
                    event?.operation == nil
                if let code = task.hostExitCode {
                    if mayContinue {
                        Text(L10n.text("Terminal exit code \(code). Verify the result before continuing."))
                    } else {
                        Text(L10n.text("Terminal exit code \(code). Check the recorded result."))
                            .accessibilityIdentifier("reply-recorded-result")
                    }
                } else if mayContinue {
                    Text(L10n.text("Check the recorded result before continuing. New actions require approval."))
                } else {
                    Text(L10n.text("The host recorded a response. Check the target before making another request."))
                }
                if mayContinue {
                    if event?.unresolvedDelivery == true {
                        Text(L10n.text("The last model request may already count toward usage. Continuing may use another request."))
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
                    Text(L10n.text("Delivery is unconfirmed. This request may already count toward usage. Check the recorded outcome before making a new request."))
                        .foregroundStyle(DesktopWarning())
                    checkOutcome
                } else if task.needsFreshMessage {
                    Text(L10n.text("The original authorization is missing. This reply can’t continue. Choose the model and sources again, then send a new message."))
                        .accessibilityIdentifier("reply-new-message-required")
                } else if event?.requiresReview == true {
                    Text(L10n.text("Review your sources and send a new message to continue."))
                        .accessibilityIdentifier("reply-review-required")
                } else if !archived {
                    if task.hostRecovery == .approvalExpired {
                        Text(L10n.text("The pending action wasn’t sent. Continuing requires a new review."))
                    }
                    retry
                }
            } else if task.status == .failed {
                if task.error == RunSummary.reselectForNewMessage {
                    Text(L10n.text("This one-time selection has expired. You can’t retry this reply. Add the materials you need to a new message and send it."))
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
