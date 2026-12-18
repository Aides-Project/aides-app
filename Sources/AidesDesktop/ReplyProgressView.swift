import AidesCore
import SwiftUI

struct ReplyProgressView: View {
    struct Identity: Hashable { let taskID: UUID }

    let workspace: Workspace
    let task: RunSummary
    let origin: UUID
    let streaming: Bool
    let archived: Bool
    let canReview: Bool
    let review: () -> Void

    @ViewState private var expanded = false
    @ViewState private var headline = ReplyHeadline()
    @ViewState private var history = ReplyHistory()
    @ViewState private var unavailable = false

    var body: some View {
        let latest = workspace.taskProgress?[task.id]
        let current = latest?.status == task.status ? latest : nil
        let active = task.isPendingReply
        let project = task.hasOperations == true || current?.operation != nil
        let sequence = expanded ? current?.sequence ?? 0 : nil

        VStack(alignment: .leading, spacing: 6) {
            if active {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let elapsed = max(0, Int(tick.date.timeIntervalSince(task.updatedAt)))
                    if ReplyHeadline.showsSteps(task, event: current, now: tick.date) {
                        let display = headline.current
                        let shown = display?.attemptID == current?.attemptID && display?.hasStep == true ? display : current
                        HStack {
                            disclosure(shown)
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
                            .disabled(workspace.isWorking)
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
            } else if !project || workspace.replyOrigins != nil {
                disclosure(current)
            }
            if expanded { steps }
            if project {
                ProjectOperationRow(workspace: workspace, task: task, event: current, archived: archived)
            } else if !active {
                ReplyRecovery(workspace: workspace, task: task, event: current ?? (task.status.isTerminal ? history.events.last : nil),
                              archived: archived, canReview: canReview, review: review)
            }
        }
        .desktopUIFont(.callout)
        .foregroundStyle(.secondary)
        .padding(.top, streaming && current?.hasStep != true ? 0 : 12)
        .onChange(of: task.status) { _, _ in expanded = false }
        .task(id: current) {
            guard let current else { return }
            if let delay = headline.receive(current, now: .now) {
                do {
                    try await Task.sleep(for: .seconds(delay))
                    _ = headline.receive(current, now: .now)
                } catch {}
            }
        }
        .task(id: sequence) {
            if sequence != nil { await readHistory() }
        }
    }

    private func timer(_ seconds: Int) -> some View {
        Text(L10n.text("\(seconds)s")).monospacedDigit().fixedSize()
            .accessibilityLabel(L10n.text("Elapsed time in seconds: \(seconds)"))
    }

    private func disclosure(_ event: TaskProgress?) -> some View {
        let title: String
        if task.status == .completed, let final = event ?? history.events.last,
           final.verified > 0 || final.missing > 0 {
            title = L10n.text("Checked: \(final.verified) · Missing: \(final.missing)")
        } else if task.status == .completed {
            title = L10n.text("Reply saved")
        } else {
            title = event.map { L10n.text($0.headline) } ?? fallbackTitle
        }
        return Button {
            expanded.toggle()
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

    private var steps: some View {
        VStack(alignment: .leading, spacing: 6) {
            if history.truncated {
                Text(L10n.text("Earlier steps are no longer available."))
            }
            ForEach(history.events, id: \.sequence) { step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(step.date.formatted(.dateTime.hour().minute().second().locale(L10n.locale))).monospacedDigit().fixedSize()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(step.status == .completed ? L10n.text("Reply saved") : L10n.text(step.headline))
                        if step.hasStep && (step.verified > 0 || step.missing > 0) {
                            Text(L10n.text("Checked: \(step.verified) · Missing: \(step.missing)"))
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if unavailable {
                Text(L10n.text("Could not load the steps. Reopen this list to try again."))
            } else if history.events.isEmpty {
                ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Loading steps"))
            }
        }
        .desktopUIFont(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 6)
        .padding(.leading, 14)
    }

    private func readHistory() async {
        unavailable = false
        do {
            var loaded = history
            while true {
                let page = try await workspace.replySteps(for: task.id, origin: origin, after: loaded.after)
                try Task.checkCancellation()
                try loaded.append(page, for: task, origin: origin)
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
    let canReview: Bool
    let review: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if task.hasOperations == true || event?.operation != nil {
                Text(L10n.text("Review the project settings before sending a new request."))
            } else if task.status == .waiting {
                if event?.requiresReview == true {
                    Text(L10n.text("Review your sources and send a new message to continue."))
                    reviewAction
                } else if !archived {
                    if event?.reason == .deliveryUnknown {
                        Text(L10n.text("The last request may already count toward usage. Continuing may use another request."))
                    }
                    retry
                    if canReview { reviewAction }
                }
            } else if task.status == .failed {
                Text(L10n.text("Check the model and your connection, then send a new message."))
            } else if task.status == .completed, (event?.missing ?? 0) > 0 {
                Text(L10n.text("Some evidence was missing. Check your sources or add the missing material."))
                reviewAction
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

    @ViewBuilder private var reviewAction: some View {
        if !archived {
            if canReview {
                Button(L10n.text("Review sources"), action: review)
            } else {
                Text(L10n.text("Choose a model before sending"))
            }
        }
    }

    @ViewBuilder private var retry: some View {
        if workspace.state.models.contains(where: { $0.id == task.modelID && $0.needsMLXReplacement }) {
            let models = workspace.state.models.filter(\.supportsLocalFiles)
            Menu(L10n.text("Choose MLX model")) {
                if models.isEmpty { Text(L10n.text("Download a local model in Settings first.")) }
                ForEach(models) { model in
                    Button(model.name) {
                        Task { await workspace.rebindReplyModel(task.id, to: model.id) }
                    }
                }
            }.desktopSelectionControl()
        } else if workspace.replyOrigins == nil || event?.status == .waiting {
            Button(L10n.text("Continue reply")) {
                Task { await workspace.resume(task.id, after: event?.sequence) }
            }
        }
    }
}
