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

extension HomeResearchDetail {
    var checkSummary: String {
        switch comparisonRecord {
        case .direct: L10n.text("Subtasks were off. The model compared both messages directly.")
        case .solo: L10n.text("Subtasks were allowed. The model started none.")
        case .firstOnly: L10n.text("Only the S1 check returned matching quotes.")
        case .secondOnly: L10n.text("Only the S2 check returned matching quotes.")
        case .both: L10n.text("Quotes from both checks match S1 and S2.")
        case .noneReturned: L10n.text("Neither check returned a verified quote.")
        case .none: L10n.text("Subtask activity could not be confirmed.")
        }
    }
}

extension HomeResearchProposal {
    var comparisonCost: String? {
        guard sources != nil else { return nil }
        if delivery?.separateChecks == true {
            return L10n.text("Separate checks without planning, normally 3 requests")
        }
        if subagents == .v2 { return L10n.text("Automatic planning, 2 to 4 requests") }
        return L10n.text("Direct comparison of both messages, 1 request")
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
    @ViewState private var choosing = false
    @FocusState private var backFocused: Bool
    @FocusState private var checkChoiceFocused: Bool
    @ViewState private var locateCopies = 0

    private var current: Bool { draft.current(in: workspace) }
    private var picking: Bool {
        // Observe the local navigation state even on the first editor render,
        // before comparison is enabled in the observable draft.
        choosing && draft.page == .compose && draft.pending == nil && draft.review == nil && draft.comparing
    }
    private var showCheckChoice: Bool {
        draft.page == .compose && draft.pending == nil && draft.review == nil &&
            draft.needsCheckChoice && !draft.localDeliveryConflict && !draft.audienceConflict
    }
    private var summaries: [HomeResearchSummary] { draft.summaries(in: workspace) }
    private var validReview: Bool {
        guard let review = draft.review else { return false }
        return draft.canConfirm(review, in: workspace)
    }

    var body: some View {
        ScrollViewReader { reader in
            contents
                .environment(\.comparisonCopyFocus, locateCopies)
                .onChange(of: locateCopies) { _, _ in
                    reader.scrollTo(ComparisonCopyLocation.anchor, anchor: .center)
                }
        }
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: validReview && draft.review?.materials != nil ? 6 : 14) {
            heading
            if current {
                ScrollView {
                    VStack(alignment: .leading, spacing: draft.review?.materials == nil ? 13 : 7) {
                        if showCheckChoice { checkChoice }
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
                            } else if picking {
                                SettingsActions {
                                    Text(L10n.text("Selected \(draft.selection(in: workspace).count) of 2"))
                                        .desktopUIFont(.headline)
                                        .accessibilityIdentifier("home-research-selection-count")
                                    stopComparing
                                }
                                if !showCheckChoice, let error = draft.failure {
                                    Text(verbatim: error).desktopUIFont(.callout).foregroundStyle(palette.warning)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .accessibilityIdentifier("home-research-comparison-warning")
                                }
                                HomeResearchChoices(workspace: workspace, draft: draft)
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
                        if !picking, !showCheckChoice, !draft.audienceConflict, let error = draft.failure {
                            Text(verbatim: error).desktopUIFont(.callout).foregroundStyle(palette.warning)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(draft.review?.token)
                .id(showCheckChoice)
                .id(picking)
                .id(draft.delegationConflict)
                .id(draft.localDeliveryConflict)
                .id(picking && draft.audienceConflict)
                .task(id: draft.audienceConflict ? draft.failure : nil) {
                    if draft.audienceConflict, let warning = draft.failure {
                        if picking { backFocused = true }
                        AccessibilityNotification.Announcement(warning).post()
                    }
                }
                .task(id: draft.localDeliveryConflict) {
                    if draft.localDeliveryConflict, let warning = draft.failure {
                        AccessibilityNotification.Announcement(warning).post()
                    }
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY + 2 < geometry.contentSize.height
                } action: { _, overflow in
                    moreBelow = overflow
                }
                .overlay(alignment: .bottom) {
                    if moreBelow && !(validReview && draft.review?.materials != nil) {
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
            if validReview && draft.review?.materials != nil {
                Label(draft.review?.proposal.delivery == nil ? L10n.text("Scroll to review both messages")
                                                            : L10n.text("Scroll to review each recipient and both messages"),
                      systemImage: "chevron.down")
                    .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .opacity(moreBelow ? 1 : 0).accessibilityHidden(!moreBelow)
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
            if draft.review != nil { draft.edit(keepingSubagents: true) }
            else if picking { choosing = false }
            else { draft.close() }
        }
        .onChange(of: workspace.home.isRechecking || current) { _, active in
            if !active { draft.close() }
        }
        .onChange(of: draft.projection(in: workspace)) { draft.recover(in: workspace) }
        .onChange(of: workspace.acceptsCurrentInput) { draft.recover(in: workspace) }
        .onChange(of: draft.separateChecksAvailable(in: workspace)) { draft.recover(in: workspace) }
        .task(id: draft.review?.token) { await draft.expireReview() }
        .task(id: draft.detailKey(in: workspace)) {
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
            Text(L10n.text("Content already sent to the model can’t be recalled. The original chat stays in place."))
        }
    }

    private var heading: some View {
        HStack {
            Text(headingTitle)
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

    private var headingTitle: String {
        if picking { return L10n.text("Choose two messages") }
        if draft.review?.materials != nil { return L10n.text("Review comparison") }
        return draft.review == nil ? L10n.text("Background research") : L10n.text("Review this question")
    }

    // A capability can disappear while either editor is scrolled to the end.
    // Put the reason before the actions, and keep the original choices intact.
    private var checkChoice: some View {
        let canRetry = draft.separateChecksAvailable(in: workspace)
        let warning = canRetry
            ? L10n.text("Your selections are unchanged. Choose how to check the messages again.")
            : draft.failure ?? L10n.text("This host can’t run separate checks. Your selections are unchanged. Choose how to continue.")
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: warning)
                .desktopUIFont(.callout).foregroundStyle(palette.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("home-research-check-choice-notice")
            Button(L10n.text("Switch to automatic planning")) {
                draft.chooseChecks(separately: false, in: workspace)
            }
            .desktopLink()
            .focused($checkChoiceFocused)
            .accessibilityIdentifier("home-research-use-automatic")
            if canRetry {
                Button(L10n.text("Review separate checks again")) {
                    draft.chooseChecks(separately: true, in: workspace)
                }
                .desktopLink()
                .accessibilityIdentifier("home-research-reselect-checks")
            }
        }
        .accessibilityElement(children: .contain)
        .disabled(draft.busy)
        .task(id: draft.busy) {
            guard !draft.busy, !Task.isCancelled else { return }
            checkChoiceFocused = true
            AccessibilityNotification.Announcement(warning).post()
        }
    }

    private var editor: some View {
        let state = workspace.state
        let names = ChatReferenceNames(state)
        let chats = state.chats.filter { $0.archivedAt == nil }
        let models = state.models.filter { state.researchRoute($0.id) != nil }
        return VStack(alignment: .leading, spacing: 12) {
            if draft.audienceConflict, let warning = draft.failure {
                Text(verbatim: warning).desktopUIFont(.callout).foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(draft.comparing ? L10n.text("Ask what you want to compare. Changing the chat or model clears your selection.")
                                     : L10n.text("Include the facts needed to answer. The model can’t see earlier messages or files."))
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            if draft.comparing || draft.comparisonAvailable(in: workspace) {
                let selected = draft.selection(in: workspace).count
                Button {
                    if !draft.comparing { draft.setComparing(true, in: workspace) }
                    choosing = draft.comparing
                } label: {
                    Label(draft.comparing ? L10n.text("Choose messages (\(selected)/2)") : L10n.text("Compare two messages…"),
                          systemImage: "text.bubble")
                }
                .desktopLink()
                .disabled(state.researchChat(draft.chatID) == nil || state.researchRoute(draft.modelID) == nil)
                .accessibilityIdentifier("home-research-compare")
                if selected == 2 { HomeResearchSubagentChoice(workspace: workspace, draft: draft) }
                if draft.comparing { stopComparing }
            }
            if draft.needsSharingChoice && !draft.comparing {
                Text(L10n.text("Continuing without a comparison sends the full draft, including any parts you left out."))
                    .desktopUIFont(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L10n.text("Use the full question for research")) { draft.useWholeDraft(in: workspace) }
                    .desktopLink()
                    .accessibilityIdentifier("home-research-use-whole-draft")
            }
            visibility
        }
        .disabled(draft.busy)
    }

    private var stopComparing: some View {
        Button(L10n.text("Cancel comparison")) {
            draft.setComparing(false, in: workspace)
            choosing = false
        }
        .desktopLink().disabled(draft.busy)
        .accessibilityIdentifier("home-research-stop-comparison")
    }

    private var visibility: some View {
        Text(L10n.text("Paired devices with chat access can see the submitted question and report and cancel the task. Only this Mac tracks it in Home."))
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
            if review.materials == nil {
                Text(L10n.text("Paired devices with chat access can see the question and report and cancel the task."))
                    .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        SettingsDetail(L10n.text("Model"), value: review.route.model)
        if let cost = review.proposal.comparisonCost {
            Text(verbatim: cost)
                .desktopUIFont(.callout, weight: .medium)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("home-research-review-cost")
        }
        Divider()
        if let delivery = review.proposal.delivery, let materials = review.materials {
            if let selection = draft.comparisonDraft {
                Text(verbatim: selection.reviewedSummary)
                    .desktopUIFont(.callout, weight: .medium)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("home-research-withheld")
            }
            ComparisonScopePreview(delivery: delivery, originals: materials.map(\.text))
            Text(L10n.text("The final comparison also uses any subtask suggestions and verified quotes. No other history, memory, browsing or tools."))
                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(materials.enumerated()), id: \.element.source) { index, material in
                ResearchMessage(material: material, number: index + 1, state: workspace.state,
                                numbered: true, headingOnly: true)
            }
        } else {
            Text(verbatim: review.proposal.question)
                .desktopContentFont().fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("home-research-reviewed-question")
            if let materials = review.materials {
                Text(L10n.text("Only your question and both full messages are sent. No other history, memory, browsing or tools."))
                    .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                sources(materials, canOpen: false, numbered: false)
            }
        }
        if review.materials != nil {
            Text(verbatim: review.proposal.delivery != nil
                 ? ccText("Paired devices with chat access can cancel the task and see the submitted question and report. The report may quote both originals. Parts kept on this Mac are not shared.",
                          "有权查看此聊天的配对设备可取消任务、查看已发送的问题内容和报告。报告可能引用两条原文。仅留本机的段落不会共享。")
                 : L10n.text("Paired devices with access can cancel and see the question and report, including quotes."))
                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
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
        if let submitted = draft.submittedQuestion {
            Text(verbatim: submitted).desktopContentFont().textSelection(.enabled)
                .accessibilityIdentifier("home-research-submitted-question")
        }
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
        if summary.subagents?.supportsChecks == true {
            HomeResearchProgress(workspace: workspace, summary: summary)
                .disabled(draft.busy)
        }
        if let detail, detail.answer != nil, detail.materials?.count == 2 {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.text("Host record")).desktopUIFont(.caption, weight: .semibold)
                Text(verbatim: detail.checkSummary).desktopUIFont(.callout, weight: .medium)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("home-research-check-summary")
        }
        if summary.canCancel && !draft.cancelling {
            Text(L10n.text("Closing this window keeps the task running."))
                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text(L10n.text("Last updated \(HomeAgentCopy.date(summary.updatedAt))"))
            .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
        if let answer = detail?.answer {
            Text(detail?.materials == nil
                 ? L10n.text("One model response based only on your question. No sources were fetched. Check any action against its receipt.")
                 : L10n.text("The comparison uses both messages. Check the conclusions yourself and confirm actions against receipts."))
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
        if let materials = detail?.materials { sources(materials, canOpen: true, numbered: summary.subagents?.supportsChecks == true) }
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

    @ViewBuilder private func sources(_ materials: [HomeResearchMaterial], canOpen: Bool, numbered: Bool) -> some View {
        ForEach(Array(materials.enumerated()), id: \.element.source) { index, material in
            Divider()
            ResearchMessage(material: material, number: index + 1, state: workspace.state, numbered: numbered)
            if canOpen {
                Button {
                    Task {
                        guard let navigation, let link = await draft.source(material, in: workspace) else { return }
                        draft.close()
                        navigation.open(link)
                    }
                } label: {
                    Label(L10n.text("Open message \(index + 1)"), systemImage: "arrow.up.right")
                }
                .desktopLink().disabled(draft.busy || navigation == nil)
                .accessibilityIdentifier("home-research-source-\(index)")
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if current, draft.page == .compose, draft.pending == nil, !workspace.acceptsCurrentInput {
                Text(verbatim: Workspace.inputPolicyNotice)
                    .desktopUIFont(.callout)
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("home-research-input-policy")
            }
            if current, draft.page == .compose, draft.review == nil, draft.pending == nil, draft.comparing,
               let scope = draft.comparisonDraft, scope.requiresCopyReview, !scope.copiesApproved,
               !showCheckChoice, !draft.localDeliveryConflict, !draft.audienceConflict, scope.previewDelivery != nil {
                ComparisonCopyLocation(request: $locateCopies)
            }
            if current, validReview, let review = draft.review {
                Text(verbatim: reviewScope(review))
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

    private func reviewScope(_ review: HomeResearchReview) -> String {
        let receiver = provider(review.route)
        if review.proposal.delivery?.separateChecks == true {
            return L10n.text("Separate read-only checks, normally 3 requests to \(receiver) using the same model.")
        }
        if review.proposal.subagents == .v2 {
            return L10n.text("Read-only subtasks allowed. 2 to 4 requests in total to \(receiver) using the same model.")
        }
        if review.materials != nil {
            return L10n.text("Direct comparison, 1 read-only request to \(receiver).")
        }
        return L10n.text("Send only this question to \(receiver) for read-only analysis. No history, memory, browsing or tools.")
    }

    @ViewBuilder private var composeActions: some View {
        if let review = draft.review {
            Button(L10n.text("Back")) { draft.edit(keepingSubagents: true) }
                .accessibilityIdentifier("home-research-back")
            let title = if review.materials == nil { L10n.text("Send and start research") }
                else if draft.comparisonDraft?.hasWithheld == true { L10n.text("Send selected parts and compare") }
                else { L10n.text("Send and compare") }
            Button(title) {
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
            if picking {
                Button(L10n.text("Back")) { choosing = false }
                    .disabled(draft.busy)
                    .focused($backFocused)
                    .accessibilityIdentifier("home-research-edit-question")
            }
            Button(draft.comparing ? L10n.text("Review comparison") : L10n.text("Review question")) {
                Task { await draft.prepare(in: workspace) }
            }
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

/// Only render the host's approved title and text. A chat's current title
/// can be derived from another message that was excluded from this search.
private struct ResearchMessage: View {
    let material: HomeResearchMaterial
    let number: Int?
    let state: AppState
    var compact = false
    var numbered = false
    var headingOnly = false
    @ViewState private var expanded = false
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        let source = material.source
        let location = WorkspaceSourceDetails(source, in: state).location
        VStack(alignment: .leading, spacing: 5) {
            let title = location.map { L10n.text("\(material.title) (\($0))") } ?? material.title
            Text(verbatim: title).desktopUIFont(.body, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true)
            let version = number.map { numbered ? L10n.text("Original S\($0), v\(source.version)")
                                               : L10n.text("Message \($0), v\(source.version)") }
                ?? L10n.text("Message v\(source.version)")
            Text(verbatim: version)
                .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
            if !headingOnly {
                Text(verbatim: material.text).desktopContentFont()
                    .lineLimit(compact && !expanded ? 3 : nil)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if compact {
                Button(expanded ? L10n.text("Collapse message") : L10n.text("Show full message")) {
                    expanded.toggle()
                }
                .desktopLink()
                .accessibilityIdentifier("home-research-expand-" + source.id.uuidString)
            }
        }
    }
}

private struct HomeResearchChoices: View {
    let workspace: Workspace
    @Bindable var draft: HomeResearchDraft
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        let selected = draft.selection(in: workspace)
        let ids = Set(selected.map(\.source))
        let candidates = draft.candidates(in: workspace).filter { !ids.contains($0.source) }
        VStack(alignment: .leading, spacing: 12) {
            if draft.query.trimmed.count > 128 {
                Text(L10n.text("Use 128 characters or fewer.")).foregroundStyle(palette.warning)
            }
            if draft.question.trimmed.isEmpty {
                Text(L10n.text("Go back and add a question before reviewing."))
                    .foregroundStyle(palette.warning)
            }
            if selected.count < 2 {
                Text(L10n.text("Search other chats for messages sent from this Mac or another paired device to the same model using the same subscription account. Select and confirm both originals for each comparison."))
                    .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                searchField
            } else {
                HomeResearchSubagentChoice(workspace: workspace, draft: draft)
            }
            ForEach(Array(selected.enumerated()), id: \.element.source) { index, item in
                ResearchMessage(material: item, number: index + 1, state: workspace.state, compact: true,
                                numbered: draft.subagents == .v2)
                Button(L10n.text("Remove message \(index + 1) from comparison")) { draft.toggle(item, in: workspace) }
                    .desktopLink()
                    .accessibilityIdentifier("home-research-remove-\(index)")
                Divider()
            }
            if selected.count < 2 && draft.searched(in: workspace) {
                if candidates.isEmpty {
                    Text(L10n.text("No other available messages match. Try different words."))
                        .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(candidates, id: \.source) { item in
                    ResearchMessage(material: item, number: nil, state: workspace.state, compact: true)
                    Button(L10n.text("Choose message")) { draft.toggle(item, in: workspace) }
                        .desktopLink()
                        .accessibilityLabel(L10n.text("Choose \(item.title), message v\(item.source.version)"))
                        .accessibilityIdentifier("home-research-choose-" + item.source.id.uuidString)
                    Divider()
                }
            }
        }
        .disabled(draft.busy)
    }

    private var searchField: some View {
        HStack {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(palette.secondary.color).accessibilityHidden(true)
                TextField(L10n.text("Search your messages"), text: $draft.query)
                    .textFieldStyle(.plain)
                    .onSubmit(search)
                    .accessibilityIdentifier("home-research-query")
            }
            .desktopInput(.search).layoutPriority(1)
            Button(L10n.text("Search"), action: search)
                .fixedSize().disabled(!draft.canSearch(in: workspace))
                .accessibilityIdentifier("home-research-search")
        }
    }

    private func search() {
        guard draft.canSearch(in: workspace) else { return }
        Task { await draft.search(in: workspace) }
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
