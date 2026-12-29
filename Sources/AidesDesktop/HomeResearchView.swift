import AidesCore
import SwiftUI

struct HomeResearchButton: View {
    let workspace: Workspace
    let draft: HomeResearchDraft

    var body: some View {
        let tasks = workspace.home.snapshot?.research ?? []
        let count = tasks.filter(\.canCancel).count
        let title = if draft.current(in: workspace) && draft.pending != nil { L10n.text("Check research status") }
            else if draft.current(in: workspace) && !draft.question.isEmpty { L10n.text("Continue research draft…") }
            else if count > 0 { L10n.text("Background research (\(count))") }
            else if tasks.isEmpty { L10n.text("New background research…") }
            else { L10n.text("Background research") }
        Button { draft.show(in: workspace) } label: {
            ViewThatFits(in: .horizontal) {
                Text(verbatim: title).fixedSize()
                Label(title, systemImage: "text.magnifyingglass").labelStyle(.iconOnly)
            }
        }
        .desktopLink()
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("home-research")
        .disabled(workspace.home.researchLease == nil)
    }
}

struct HomeResearchSheet: View {
    let workspace: Workspace
    @Bindable var draft: HomeResearchDraft
    @Environment(\.chatMessageNavigation) private var navigation
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var type
    @ViewState private var cancelling: HomeResearchReference?
    @ViewState private var discarding = false
    @ViewState private var moreBelow = false

    private var current: Bool { draft.current(in: workspace) }
    private var summaries: [HomeResearchSummary] { draft.summaries(in: workspace) }
    private var validReview: Bool {
        guard let review = draft.review else { return false }
        return draft.canConfirm(review, in: workspace)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading
            if current {
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        switch draft.page {
                        case .compose:
                            if let review = draft.review {
                                if validReview {
                                    reviewContent(review)
                                } else {
                                    Text(L10n.text("This review expired or the destination changed. Go back and review again."))
                                        .foregroundStyle(palette.warning)
                                }
                            } else if draft.pending != nil {
                                pending
                            } else {
                                editor
                            }
                        case .list: taskList
                        case .task:
                            if let summary = draft.selected(in: workspace) {
                                taskContent(summary)
                            } else {
                                Text(L10n.text("This item is no longer available."))
                            }
                        }
                        if let error = draft.failure {
                            Text(verbatim: error).desktopUIFont(.callout).foregroundStyle(palette.warning)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(draft.review?.token)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY + 2 < geometry.contentSize.height
                } action: { _, overflow in
                    moreBelow = overflow
                }
                .overlay(alignment: .bottom) {
                    if moreBelow {
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.secondary.color)
                            .frame(height: 14)
                            .offset(y: 14).allowsHitTesting(false)
                            .accessibilityLabel(L10n.text("More below"))
                    }
                }
            } else {
                ProgressView(L10n.text("Checking the workspace…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            footer
        }
        .desktopUIFont(.body)
        .padding(20)
        .frame(minWidth: 350, idealWidth: 470, maxWidth: 640, minHeight: 330, idealHeight: 455, maxHeight: 660)
        .privacySensitive()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-research-sheet")
        .onExitCommand {
            if draft.review != nil { draft.edit() } else { draft.close() }
        }
        .onChange(of: workspace.home.isRechecking || current) { _, active in
            if !active { draft.close() }
        }
        .onChange(of: workspace.home.snapshot?.research) { draft.recover(in: workspace) }
        .task(id: draft.review?.token) { await draft.expireReview() }
        .task(id: draft.selected(in: workspace)) {
            if draft.selected(in: workspace) != nil { await draft.loadDetail(in: workspace) }
        }
        .confirmationDialog(L10n.text("Cancel this research task?"), isPresented: Binding(
            get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }
        ), titleVisibility: .visible, presenting: cancelling) { reference in
            Button(L10n.text("Cancel research"), role: .destructive) {
                Task { await draft.cancel(reference, in: workspace) }
            }
            Button(L10n.text("Keep running"), role: .cancel) {}
        } message: { _ in
            Text(L10n.text("A question already sent to the model can’t be recalled. The original chat stays in place."))
        }
    }

    private var heading: some View {
        HStack {
            Text(draft.review == nil ? L10n.text("Background research") : L10n.text("Review this question"))
                .desktopUIFont(.title3, weight: .semibold).accessibilityAddTraits(.isHeader)
            Spacer()
            if current && draft.review == nil && draft.page != .list && !summaries.isEmpty {
                Button { draft.navigate(.list) } label: {
                    Label(L10n.text("Research tasks"), systemImage: "list.bullet").labelStyle(.iconOnly)
                }
                .buttonStyle(DesktopIconButtonStyle()).disabled(draft.busy)
                .help(L10n.text("Research tasks")).accessibilityIdentifier("home-research-tasks")
            }
            Button { draft.close() } label: {
                Label(L10n.text("Close"), systemImage: "xmark").labelStyle(.iconOnly)
            }
            .buttonStyle(DesktopIconButtonStyle()).help(L10n.text("Close"))
            .accessibilityIdentifier("home-research-close")
        }
    }

    private var editor: some View {
        let state = workspace.state
        let names = ChatReferenceNames(state)
        let chats = state.chats.filter { $0.archivedAt == nil }
        let models = state.models.filter { state.researchRoute($0.id) != nil }
        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("Include the facts needed to answer. The model can’t see earlier messages or files."))
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $draft.question)
                .desktopContentFont()
                .frame(height: max(92, type.contentSize * 3.95))
                .desktopInput(.multiline)
                .accessibilityLabel(L10n.text("Question"))
                .accessibilityIdentifier("home-research-question")
            if draft.question.trimmed.count > 20_000 {
                Text(L10n.text("Use 20,000 characters or fewer.")).foregroundStyle(palette.warning)
            }
            if chats.isEmpty {
                Text(L10n.text("Create an ordinary chat first. Your research draft will stay in this window."))
                    .foregroundStyle(palette.secondary.color)
            } else {
                DesktopPicker(L10n.text("Save in chat"), selection: $draft.chatID,
                              options: chats.map { .init($0.id, names.title($0)) },
                              placeholder: L10n.text("Choose a chat"))
                    .accessibilityIdentifier("home-research-chat")
            }
            if models.isEmpty {
                Text(L10n.text("Research needs an enabled ChatGPT subscription and an available model."))
                    .foregroundStyle(palette.secondary.color)
            } else {
                DesktopPicker(L10n.text("Model"), selection: $draft.modelID,
                              options: models.map { .init($0.id, $0.localPickerName, detail: $0.model) },
                              placeholder: L10n.text("Choose a model"))
                    .accessibilityIdentifier("home-research-model")
            }
            visibility
        }
        .disabled(draft.busy)
    }

    private var visibility: some View {
        Text(L10n.text("Paired devices with chat access can see the question and report and cancel the task. Only this Mac tracks it in Home."))
            .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func chatLabel(_ id: UUID) -> String {
        let state = workspace.state
        guard let chat = state.researchChat(id) else { return L10n.text("Unknown") }
        return ChatReferenceNames(state).title(chat)
    }

    @ViewBuilder private func reviewContent(_ review: HomeResearchReview) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            SettingsDetail(L10n.text("Save in chat"), value: chatLabel(review.proposal.chatID))
            Text(L10n.text("Paired devices with chat access can see the question and report and cancel the task."))
                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        SettingsDetail(L10n.text("Model"), value: review.route.model)
        Divider()
        Text(verbatim: review.proposal.question)
            .desktopContentFont().fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityIdentifier("home-research-reviewed-question")
        routeVersion(review.route, context: review.contextRevision)
    }

    private func provider(_ route: ChatModelRoute) -> String {
        route.method?.chatBillingLabel(in: DesktopLocalization.shared.language) ?? route.kind.label
    }

    @ViewBuilder private func routeVersion(_ route: ChatModelRoute, context: Int) -> some View {
        if let version = route.credentialRevision {
            Text(L10n.text("Connection v\(version), context v\(context)"))
                .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
        } else {
            Text(L10n.text("Context version \(context)"))
                .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
        }
    }

    @ViewBuilder private var pending: some View {
        if draft.busy {
            ProgressView(L10n.text("Checking acceptance…"))
        } else {
            Text(L10n.text("No confirmation yet. Check the original task before starting another request. Refreshing won’t send it again."))
        }
        Text(verbatim: draft.question).desktopContentFont().textSelection(.enabled)
    }

    @ViewBuilder private var taskList: some View {
        let tasks = summaries
        if tasks.isEmpty {
            Text(L10n.text("No research tasks are available on this Mac."))
        }
        ForEach(tasks) { task in
            Button { draft.select(task.reference, in: workspace) } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: task.questionTitle.isEmpty ? task.chatTitle : task.questionTitle)
                            .desktopContentFont().lineLimit(2).multilineTextAlignment(.leading)
                        Text(verbatim: task.progressLabel + "  " + HomeAgentCopy.date(task.updatedAt))
                            .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(palette.secondary.color)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home-research-detail-" + task.id.uuidString)
            if task.id != tasks.last?.id { Divider() }
        }
    }

    @ViewBuilder private func taskContent(_ summary: HomeResearchSummary) -> some View {
        let detail = draft.report(in: workspace)
        Text(draft.cancelling ? L10n.text("Cancelling research…") : summary.progressLabel)
            .desktopUIFont(.body, weight: .semibold)
            .accessibilityIdentifier("home-research-progress")
        if summary.canCancel && !draft.cancelling {
            Text(L10n.text("Closing this window keeps the task running."))
                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text(L10n.text("Last updated \(HomeAgentCopy.date(summary.updatedAt))"))
            .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
        if let answer = detail?.answer {
            Text(L10n.text("One model response based only on your question. No sources were fetched. Check any action against its receipt."))
                .desktopUIFont(.callout, weight: .medium).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("home-research-report-scope")
            Text(verbatim: answer).desktopContentFont().fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("home-research-answer")
        }
        Divider()
        DesktopSectionHeader(L10n.text("Question"))
        Text(verbatim: detail?.question ?? summary.questionTitle)
            .desktopContentFont().fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        SettingsDetail(L10n.text("Chat"), value: chatLabel(summary.chatID))
        SettingsDetail(L10n.text("Model"), value: provider(summary.route) + " / " + summary.route.model)
        routeVersion(summary.route, context: summary.contextRevision)
        if draft.failure != nil {
            Button(L10n.text("Refresh")) {
                Task {
                    await draft.check(in: workspace)
                    await draft.loadDetail(in: workspace)
                }
            }
            .desktopLink()
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if current, validReview, let review = draft.review {
                Text(L10n.text("Send only this question to \(provider(review.route)) for read-only analysis. No history, memory, browsing or tools."))
                    .desktopUIFont(.callout, weight: .medium)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("home-research-scope")
            }
            SettingsActions(alignment: .trailing) {
                if current {
                    switch draft.page {
                    case .compose: composeActions
                    case .list:
                        Button(draft.question.isEmpty ? L10n.text("New research") : L10n.text("Continue draft")) {
                            draft.navigate(.compose)
                        }
                        .buttonStyle(.desktopFlatProminent)
                        .disabled(draft.busy)
                        .accessibilityIdentifier("home-research-new")
                    case .task:
                        if let summary = draft.selected(in: workspace) {
                            taskActions(summary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var composeActions: some View {
        if let review = draft.review {
            Button(L10n.text("Back")) { draft.edit() }
                .accessibilityIdentifier("home-research-back")
            Button(L10n.text("Send and start research")) {
                Task { await draft.confirm(review, in: workspace) }
            }
            .buttonStyle(.desktopFlatProminent)
            .disabled(!validReview)
            .accessibilityIdentifier("home-research-confirm")
        } else if draft.pending != nil {
            Button(L10n.text("Discard draft")) { discarding = true }
                .disabled(draft.busy)
                .accessibilityIdentifier("home-research-discard")
                .confirmationDialog(L10n.text("Discard this local draft?"), isPresented: $discarding,
                                    titleVisibility: .visible) {
                    Button(L10n.text("Discard draft"), role: .destructive) { draft.discardUnconfirmed() }
                    Button(L10n.text("Cancel"), role: .cancel) {}
                } message: {
                    Text(L10n.text("The host may have accepted the question. Removing your draft won’t cancel the task."))
                }
            Button(L10n.text("Check status")) { Task { await draft.check(in: workspace) } }
                .disabled(draft.busy)
                .accessibilityIdentifier("home-research-check")
        } else {
            if draft.busy { ProgressView().controlSize(.small) }
            Button(L10n.text("Review question")) { Task { await draft.prepare(in: workspace) } }
                .buttonStyle(.desktopFlatProminent)
                .disabled(!draft.canPrepare(in: workspace))
                .accessibilityIdentifier("home-research-preview")
        }
    }

    @ViewBuilder private func taskActions(_ summary: HomeResearchSummary) -> some View {
        if summary.canCancel {
            Button(draft.cancelling ? L10n.text("Cancelling…") : L10n.text("Cancel research")) {
                cancelling = summary.reference
            }
                .disabled(draft.busy)
                .accessibilityIdentifier("home-research-cancel")
        }
        Button(L10n.text("Open original task")) {
            Task {
                guard let navigation, let link = await draft.original(summary.reference, in: workspace) else { return }
                draft.close()
                navigation.open(link)
            }
        }
        .buttonStyle(.desktopFlatProminent)
        .disabled(draft.busy || navigation == nil || summary.original(in: workspace.state) == nil)
        .accessibilityIdentifier("home-research-open")
    }
}

private extension HomeResearchSummary {
    var progressLabel: String {
        switch status {
        case .queued: L10n.text("Queued")
        case .scheduled: L10n.text("Scheduled")
        case .running: dispatched ? L10n.text("Requesting analysis…") : L10n.text("Preparing research…")
        case .waitingApproval: L10n.text("Waiting for approval")
        case .completed: L10n.text("Report ready")
        case .waiting where outcomeUnknown == true, .failed where dispatched && outcomeUnknown != false:
            L10n.text("Delivery is uncertain. Check the original task and provider records. This request won’t be sent again.")
        case .waiting: L10n.text("Waiting")
        case .failed:
            dispatched ? L10n.text("No report could be verified. Check the original task.")
                : L10n.text("Research failed before the model request started.")
        case .cancelled: L10n.text("Cancelled")
        }
    }
}
