import AidesCore
import SwiftUI

struct ChatView: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let chat: Chat
    @Binding var draft: String
    @Binding var draftAttachments: [ChatFileAttachment]
    let composition: Composition?
    var draftDestination: Binding<DraftDestination?>? = nil
    var modelHere: Binding<Bool>? = nil
    @ViewState private var localModelHere = false
    private var deviceOnly: Binding<Bool> { modelHere ?? $localModelHere }
    private var locationBlocked: Bool {
        deviceOnly.wrappedValue && !(selectedModel.map { workspace.runsOnThisMac($0.kind) } ?? false)
    }
    var comparisonOriginals: Binding<[ComparisonOriginal]>? = nil
    var comparisonGuard: Binding<ComparisonDraftGuard>? = nil
    @ViewState private var localGuard = ComparisonDraftGuard()
    @ViewState private var wholeReview: ChatWholeReview?
    @ViewState private var sharedReview: ChatSharedSubagentReview?
    @ViewState private var toolReview: ChatAgentToolReview?
    @ViewState private var inlineChoice = ChatInlineSubagentChoice()
    private var protection: Binding<ComparisonDraftGuard> { comparisonGuard ?? $localGuard }
    @ViewState private var localOriginals = [ComparisonOriginal]()
    @ViewState private var comparisonReview: ChatComparisonReview?
    private var originals: Binding<[ComparisonOriginal]> { comparisonOriginals ?? $localOriginals }
    var homeDraft: HomeTaskDraft? = nil
    private var homeEdit: ChatFollowUpTarget? { homeDraft?.target }
    var finishHomeEdit: (Bool) -> Void = { _ in }
    @ViewState private var localDestination: DraftDestination?
    var manageModels: (ChatModelSetup) -> Void = { _ in }
    var documentRequest: Binding<ChatDocumentRequest?> = .constant(nil)
    var chatJump: Binding<ChatMessageJump?> = .constant(nil)

    @ViewState private var modelDialog: ChatSession?
    @ViewState private var nextSetup: (action: ChatModelSetup, session: ChatSession)?
    @ViewState private var editor = ChatComposerFocus()
    @Environment(\.homeChatPosition) private var homeChatPosition
    @ViewState private var sources = ChatTurnSources()
    @ViewState private var contextRequest: ContextRequest?
    @AppStorage(ChatFollowUpMode.preferenceKey) private var followUpMode = ChatFollowUpMode.initial
    @ViewState private var sendingFollowUp = false
    @ViewState private var rejectedFollowUp: (target: ChatFollowUpTarget, offer: Workspace.FollowUpAlternative?)?
    @ViewState private var followUpReview: ChatFollowUpReview?

    private struct ContextRequest: Identifiable {
        let id = UUID()
        let target: ChatTurnTarget
        let reference: Message?
        let review: TurnReview?
    }

    private func reviewContext(reference: Message? = nil, review: TurnReview? = nil) {
        guard let turnTarget, chat.archivedAt == nil, !workspace.isWorking else { return }
        inlineChoice.clear()
        editor.save()
        contextRequest = ContextRequest(target: turnTarget, reference: reference, review: review)
    }

    private func edit(_ action: ChatSettingEdit) {
        guard let request = ChatSettingRequest(action, in: workspace) else { return }
        editor.save()
        settingRequest = request
    }

    private var turnTarget: ChatTurnTarget? {
        guard !changedRoute else { return nil }
        return ChatTurnTarget(workspace, chat: chat, model: selectedModel)
    }

    private var messageOnly: Bool {
        workspace.nameDrafts.contains(chat.id) || workspace.turnSelections[chat.id]?.messageOnly == true
    }

    private var toolSelected: Bool { workspace.turnSelections[chat.id]?.stagesHostTools == true }

    private var materialIssue: String? {
        workspace.selectedMaterialIssue(workspace.turnSelections[chat.id], in: chat.id, attached: !draftAttachments.isEmpty)
    }

    private var contextReady: Bool {
        !workspace.hasRetiredName(in: chat.id) &&
            (!workspace.hasChange(in: chat.id) || workspace.currentChange(in: chat.id) != nil) &&
            (!messageOnly || workspace.canUseMessageOnly(in: chat.id, attached: !draftAttachments.isEmpty)) &&
            documentRequest.wrappedValue?.chatID != chat.id && materialIssue == nil &&
            sources.checked(workspace.turnSelections[chat.id], for: turnTarget, in: workspace.state)
    }

    struct Composition {
        let selectModel: (UUID) -> Void
        let send: @MainActor (String, ModelProfile, [ChatFileAttachment], ChatSubmissionApproval) async -> Void
    }

    @Environment(\.desktopTypography) private var typography

    private let chatWidth: CGFloat = 736
    private let headerHeight: CGFloat = 50

    @ViewState private var textRequest: SelectionRequest?
    @ViewState private var remember: ChatMemoryReview?
    @ViewState private var chatMemory: MemoryOwner?
    @ViewState private var attachmentOwner = WorkspacePresentation()
    @ViewState private var showsFilesMenu = false
    @ViewState private var devicePanel = false
    @ViewState private var projectAccess: ProjectEditFolderContext?
    @ViewState private var importingJUnit = false
    @ViewState private var isPickingFiles = false
    @ViewState private var settingRequest: ChatSettingRequest?
    private var availableModels: [ModelProfile] {
        workspace.state.chatModels
    }

    private var selectedModel: ModelProfile? {
        availableModels.first { $0.id == chat.modelID }
    }

    private var route: ChatModelRoute? {
        selectedModel.flatMap { ChatModelRoute($0, in: workspace.state) }
    }

    private var changedRoute: Bool {
        guard let route, let seen = workspace.chatRoutesSeen[chat.id] else { return false }
        return seen != route
    }

    private var modelPrompt: ChatModelPrompt {
        ChatModelPrompt(state: workspace.state, selected: chat.modelID,
                        connected: ChatSession(workspace) != nil, changed: changedRoute)
    }

    private var pendingReply: RunSummary? {
        ChatFollowUpTarget.firstUnfinished(in: chat.id, state: workspace.state)
    }

    /// Retain the intended recipient with the draft. A new attempt at the
    /// same task still requires review. No permission travels with the text.
    struct DraftDestination: Equatable {
        let task, origin, attempt, model: UUID?

        init(_ reply: RunSummary?) {
            task = reply?.id
            origin = reply?.inputMessageID
            attempt = reply?.followUpAttemptID
            model = reply?.modelID
        }
    }

    private var destination: Binding<DraftDestination?> { draftDestination ?? $localDestination }

    private var draftNeedsReview: Bool {
        if let homeEdit { return !homeEdit.current(in: workspace) }
        guard let intended = destination.wrappedValue, !draft.trimmed.isEmpty else { return false }
        return intended != DraftDestination(pendingReply)
    }

    private var composerText: Binding<String> {
        let shown = DraftDestination(pendingReply)
        return Binding(get: { draft }, set: { text in
            if inlineChoice.active && !draft.utf8.elementsEqual(text.utf8) { inlineChoice.clear() }
            if text.trimmed.isEmpty { destination.wrappedValue = nil }
            else if draft.trimmed.isEmpty || destination.wrappedValue == nil { destination.wrappedValue = shown }
            draft = text
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            if chat.messages.isEmpty && chat.archivedAt == nil {
                if composition == nil { chatHeader }
                Spacer()
                composerArea
                Spacer()
            } else {
                timeline
                    .overlay(alignment: .top) { chatHeader }
            }

            if let archivedAt = chat.archivedAt {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("Archived \(archivedAt.formatted(.dateTime.year().month(.abbreviated).day().locale(L10n.locale)))"))
                        .desktopUIFont(.caption, weight: .semibold).foregroundStyle(DesktopSecondary())
                    if let report = chat.report, !report.isEmpty {
                        ScrollView {
                            SelectionText(report,style:.content)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 110)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            } else if !chat.messages.isEmpty {
                composerArea
            }
        }
        .onAppear { homeChatPosition?.restoreSelection(editor) }
        .onChange(of: homeDraft?.recovered, initial: true) {
            if homeDraft?.recovered == true { finishHomeEdit(true) }
        }
        .onChange(of: inlineChoiceExpired) { _, expired in if expired { inlineChoice.clear() } }
        .onDisappear {
            inlineChoice.clear()
            homeChatPosition?.saveSelection(editor)
            workspace.invalidateName(in: chat.id)
        }
        .onChange(of: chat.id) { old, _ in
            inlineChoice.clear()
            workspace.invalidateName(in: old)
        }
        .onChange(of: route, initial: true) { old, value in
            if old != value { inlineChoice.clear(); workspace.invalidateName(in: chat.id) }
            if let value, workspace.chatRoutesSeen[chat.id] == nil {
                workspace.chatRoutesSeen[chat.id] = value
            }
        }
        .sheet(item: $modelDialog, onDismiss: {
            if let nextSetup {
                self.nextSetup = nil
                guard nextSetup.session == ChatSession(workspace), chat.archivedAt == nil else { return }
                manageModels(nextSetup.action)
            } else { editor.restore() }
        }) { session in
            ChatModelPicker(workspace: workspace, session: session, chat: chat, composition: composition) { action in
                nextSetup = (action, session)
                modelDialog = nil
            }.environment(\.desktopTypography, typography)
        }
        .sheet(item: $followUpReview, onDismiss: editor.restore) { review in
            ChatFollowUpReviewSheet(review: review, current: canConfirm(review)) { approved in
                guard followUpReview?.id == review.id else { return }
                followUpReview = nil
                if approved, canConfirm(review) {
                    submitFollowUp(to: review.target, mode: review.mode, session: review.session,
                                   review: review, retryID: review.retryID)
                }
            }
        }
        .sheet(item: $toolReview, onDismiss: editor.restore) { review in
            ChatAgentToolReviewSheet(review: review, current: canAllowTools(review)) { approved in
                guard toolReview?.id == review.id else { return }
                toolReview = nil
                guard approved else { return }
                guard canAllowTools(review) else { workspace.error = ChatAgentToolReview.changed; return }
                var approval = review.approval
                approval.agentTools = ChatAgentToolApproval(review)
                submitDraft(approval)
            }
            .id(review.id)
            .environment(\.desktopTypography, typography)
        }
        .sheet(item: $comparisonReview, onDismiss: editor.restore) { review in
            ChatComparisonReviewSheet(review: review, current: canApprove(review)) { grant in
                guard comparisonReview?.id == review.id else { return }
                comparisonReview = nil
                guard let grant else { return }
                guard canApprove(review) else { workspace.error = ChatComparisonReview.changed; return }
                var approval = review.approval
                approval.comparison = grant
                protection.wrappedValue.remember(grant)
                submitDraft(approval)
            }
            .id(review.id)
            .environment(\.desktopTypography, typography)
        }
        .sheet(item: $sharedReview, onDismiss: editor.restore) { review in
            ChatSharedSubagentReviewSheet(review: review, current: canShare(review)) { grant in
                guard sharedReview?.id == review.id else { return }
                sharedReview = nil
                guard let grant else { return }
                guard canShare(review) else { workspace.error = ChatComparisonReview.changed; return }
                var approval = review.approval
                approval.shared = grant
                submitDraft(approval)
            }
            .id(review.id)
            .environment(\.desktopTypography, typography)
        }
        .sheet(item: $wholeReview, onDismiss: editor.restore) { review in
            ChatWholeReviewSheet(review: review, current: canSendWhole(review), load: {
                guard canSendWhole(review), !workspace.isPreview else { throw ChatModelProblem.changed }
                // OptionsRequest contains the conversation IDs and locale only.
                return try await workspace.authenticated().post(
                    ["context", "options"], body: OptionsRequest(chat, locale: ccText("en", "zh-Hans")))
            }) { grant in
                guard wholeReview?.id == review.id else { return }
                wholeReview = nil
                guard let grant, canSendWhole(review), grant.matchesOriginal(draft) else { return }
                var approval = review.approval
                approval.whole = grant
                submitDraft(approval)
            }
            .id(review.id)
            .environment(\.desktopTypography, typography)
        }
        .sheet(item: $remember, onDismiss: editor.restore) { review in
            MemorySettingsView(workspace: workspace, initial: .chat(chat.id), message: review.message, excerpt: review.excerpt)
        }
        .sheet(item: $chatMemory, onDismiss: editor.restore) { owner in
            MemoryOriginSheet(workspace: workspace, owner: owner)
        }
        .sheet(item: $contextRequest, onDismiss: editor.restore) { request in
            if let selectedModel, request.target.sameReview(as: turnTarget), chat.archivedAt == nil {
                ChatContextPicker(workspace: workspace, chat: chat, model: selectedModel, target: request.target,
                                  reference: request.reference, requested: request.review, consume: editor.consume,
                                  attached: !draftAttachments.isEmpty,
                                  showAgentTools: homeEdit == nil && pendingReply == nil && !protection.wrappedValue.active,
                                  previewChecks: previewChecks,
                                  confirmChecks: { displayed, current in
                                      guard contextRequest?.id == request.id else { return }
                                      inlineChoice.confirm(displayed, current: current)
                                  })
            } else {
                VStack(spacing: 12) {
                    Text(L10n.text("Review sources after a model or permission change."))
                    Button(L10n.text("Cancel")) { contextRequest = nil }.buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction)
                }.padding(20).modalBackdropDismiss()
            }
        }
        .sheet(item: $settingRequest, onDismiss: editor.restore) { request in
            ChatSettingsSheet(workspace: workspace, request: request)
        }
        .modifier(ChatComponentHost(workspace: workspace, chat: chat))
        .modifier(AgentActionReview(workspace: workspace, chatID: chat.id))
    }

    private var chatHeader: some View {
        let target = ChatMenuTarget(chat, in: workspace)
        return HStack(spacing: 12) {
            Text(chatTitle(chat))
                .desktopUIFont(.title3)
                .lineLimit(1)
                .allowsHitTesting(false)
            Spacer(minLength: 4)
            DesktopActionMenu(iconOnly: true) {
                if chat.archivedAt == nil {
                    Button(L10n.text("Context for next message")) {
                        guard target.current(in: workspace) else { return }
                        reviewContext()
                    }
                        .disabled(turnTarget == nil || workspace.isWorking)
                    if composition == nil, let session = ChatSession(workspace) {
                        Button(ccText("Chat memory…", "对话记忆…")) {
                            guard target.current(in: workspace), session == ChatSession(workspace) else { return }
                            editor.save()
                            chatMemory = MemoryOwner(id: .chat(chat.id), session: session, origin: .chat(chat.id))
                        }
                    }
                    Button(L10n.text("Archive chat")) {
                        guard target.current(in: workspace) else { return }
                        edit(.archive(chat: chat.id, area: chat.areaID, project: chat.projectID))
                    }.disabled(ChatSession(workspace) == nil)
                }
                Button(L10n.text("Reply preferences…")) {
                    guard target.current(in: workspace) else { return }
                    edit(.preference)
                }.disabled(ChatSession(workspace) == nil)
            } label: {
                Label(L10n.text("Chat options"), systemImage: "ellipsis.circle")
            }
            .accessibilityIdentifier("chat-options")
            .help(L10n.text("Chat options"))
            .accessibilityLabel(L10n.text("Chat options"))
        }
        .padding(.horizontal, 20)
        .frame(height: headerHeight)
        .accessibilityIdentifier("chat-header")
    }

    private var timeline: some View {
        let metrics = ChatReadingMetrics(typography)
        let flow = ChatFollowUpFlow(chat:chat, state:workspace.state, workspaceID:workspace.currentWorkspaceID)
        let history = flow.visibleMessages(in:chat.messages)
        let menu = ChatMenuTarget(chat, in: workspace)
        let preview = workspace.replyPreview(for: chat.id)
        let messages = ChatReplyRows.inserting(preview, in: history)
        let hasPreview = messages.count != history.count
        let replies = ChatReplyRows(chat: chat, tasks: flow.visibleTasks(in:workspace.state.tasks), origins: workspace.replyOrigins,
                                    workspaceID: ChatPresentationMode.enabled ? workspace.currentWorkspaceID : nil,
                                    project: workspace.state.projects.first { $0.id == chat.projectID })
        let isWaiting = preview == nil && replies.hasDetachedPending
        let turns = ChatTimelineTurns(history)
        // Target the last row to correct estimates for appended replies.
        // Keep the margin outside deferred Markdown so its nested lazy
        // paragraphs stay visible when they replace the placeholder.
        let bottomTarget = isWaiting || !replies.legacyErrors.isEmpty ? nil : messages.last.flatMap { message in
            usesDeferredMarkdown(message) ? nil : message.id
        }

        return ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: 0) {
                                let streaming = hasPreview && message.id == preview?.id
                                ChatTranscriptMessage(workspace: workspace, chat: chat, message: message,
                                                      streaming: streaming, target: menu,
                                                      results: streaming ? nil : results(for: message, in: replies),
                                                      canReference: selectedModel?.kind.isLocal == true && chat.archivedAt == nil,
                                                      canReview: turnTarget != nil && !workspace.isWorking,
                                                      reference: { reviewContext(reference: message) }) { review in
                                    editor.save()
                                    remember = review
                                }
                                if let entries = flow.byOrigin[message.id] {
                                    ChatFollowUpSegments(entries:entries)
                                }
                                if let task = replies.byOrigin[message.id], message.handoff?.showsTask ?? true {
                                    ReplyProgressView(workspace: workspace, task: task, origin: message.id,
                                                      streaming: preview?.id == task.id, archived: chat.archivedAt != nil,
                                                      canReview: turnTarget != nil && !workspace.isWorking, review: { reviewContext() })
                                        // The final message already owns the task UUID as a scroll target.
                                        .id(ReplyProgressView.Identity(taskID: task.id))
                                }
                            }
                            .padding(.top, messages.first?.id == message.id ? 0 :
                                (message.isUser ? metrics.turnGap : metrics.replyGap))
                            .padding(.bottom, message.id == bottomTarget ? ChatReadingSpace.inset : 0)
                            .id(message.id)
                        }
                        if isWaiting {
                            ThinkingIndicator().padding(.top, messages.isEmpty ? 0 : metrics.replyGap)
                        }
                        ForEach(replies.legacyErrors) { task in
                            if task.needsFreshMessage || task.error != nil {
                                VStack(alignment: .leading, spacing: metrics.actionsGap) {
                                    if let error = task.error, !task.needsFreshMessage {
                                        Text(L10n.error(error)).foregroundStyle(DesktopSecondary())
                                    }
                                    ReplyRecovery(workspace: workspace, task: task, event: nil,
                                                  archived: chat.archivedAt != nil, canReview: false, review: {})
                                }
                                .padding(.top, metrics.replyGap)
                            }
                        }
                    }
                    .scrollTargetLayout()
                }
                .frame(maxWidth: metrics.columnWidth)
                .padding(.horizontal, 16)
                .padding(.top, ChatReadingSpace.inset)
                .padding(.bottom, bottomTarget == nil ? ChatReadingSpace.inset : 0)
                .frame(maxWidth: .infinity)
                .coordinateSpace(name: ChatReadingSpace.transcript)
            }
            .modifier(ChatTimelineScrolling(
                scroll: scroll, chat: chat.id, jump: chatJump, turns: turns, preview: hasPreview ? preview : nil,
                bottomTarget: bottomTarget, lastMessageID: history.last?.id,
                tail: ChatReplyTail(messages.last,followUps:flow.tail), headerHeight: headerHeight
            ))
        }
    }

    private func usesDeferredMarkdown(_ message: Message) -> Bool {
        guard message.role == .assistant, ChatPresentationMode.enabled else { return false }
        guard let presentation = message.presentation else { return ChatMarkdownView.usesDeferredLayout(message.text) }
        return presentation.blocks.contains { block in
            guard block.kind == "markdown", block.artifact == nil, let text = block.text else { return false }
            return ChatMarkdownView.usesDeferredLayout(text)
        }
    }

    private func results(for message: Message, in rows: ChatReplyRows) -> ChatReplyResultSlot? {
        guard ChatPresentationMode.enabled, message.role == .assistant,
              let turn = message.turnIdentity, message.privateReplyExpiry == nil, message.handoff == nil else { return nil }
        let progress = rows.byAnswer[message.id].map { task in
            ReplyProgressView(workspace: workspace, task: task, origin: turn.originMessageID,
                              streaming: false, archived: chat.archivedAt != nil,
                              canReview: turnTarget != nil && !workspace.isWorking,
                              review: { reviewContext() }, turn: turn)
        }
        return ChatReplyResultSlot(workspace: workspace, chat: chat, message: message, progress: progress)
    }

    private struct ServiceRunKey: Hashable { let task: UUID; let session: ChatSession }

    private var composerArea: some View {
        VStack(spacing: 0) {
            if let review = workspace.serviceReview(for: chat.id) {
                ServiceApprovalView(review: review)
                    .id(review.operationID)
                    .frame(maxWidth: chatWidth)
                    .padding(.horizontal, DesktopSurface.pageInset)
            } else if let running = pendingReply, running.status == .running, running.hasOperations == true,
               let session = ChatSession(workspace), !workspace.isPreview {
                ServiceApprovalMonitorView(workspace: workspace, session: session, run: running)
                    .id(ServiceRunKey(task: running.id, session: session))
                    .frame(maxWidth: chatWidth)
                    .padding(.horizontal, DesktopSurface.pageInset)
            }
            switch modelPrompt {
            case .setup(let replacing):
                VStack(spacing: 12) {
                    Text(replacing ? ccText("The previous model is unavailable", "之前的模型已不可用") :
                            L10n.text("Choose how to get started"))
                        .desktopUIFont(.title2, weight: .semibold)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { setupButtons }.fixedSize()
                        VStack(spacing: 8) { setupButtons }
                    }
                }
                .padding(.horizontal, DesktopSurface.pageInset).padding(.bottom, 12)
            case .changed:
                modelNotice(L10n.error(ChatModelProblem.changed.localizedDescription))
            case .replace(let legacy):
                modelNotice(legacy ? L10n.text("Choose an MLX model to replace the previous local model.") :
                    L10n.text("The selected model is unavailable. Choose another model before sending."))
            case .ready, .choose, .disconnected:
                EmptyView()
            }
            ChatFollowUpReceipts(workspace: workspace, chatID: chat.id)
                .id(chat.id)
                .frame(maxWidth: chatWidth)
                .padding(.horizontal, DesktopSurface.pageInset)
            composer
        }
    }

    private func modelNotice(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .desktopUIFont(.callout)
            .foregroundStyle(DesktopWarning())
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: chatWidth, alignment: .leading)
            .padding(.horizontal, DesktopSurface.pageInset)
            .padding(.top, 8)
    }

    @ViewBuilder private var setupButtons: some View {
        Button(L10n.text("Connect a cloud provider")) { manageModels(.cloud) }.buttonStyle(.desktopFlatProminent)
        Button(L10n.text("Download a local model")) { manageModels(.local) }.buttonStyle(.desktopFlat)
    }

    private var staleProjectCheck: Bool {
        guard let selection = workspace.projectSelections[chat.id] else { return false }
        return !workspace.canUse(selection, for: chat, model: selectedModel)
    }

    private var activeTask: RunSummary? {
        ChatFollowUpTarget.active(in: chat.id, state: workspace.state)
    }

    private var plainTextOnly: Bool {
        !protection.wrappedValue.active && draftAttachments.isEmpty && !isPickingFiles && composition == nil &&
            documentRequest.wrappedValue?.chatID != chat.id && !workspace.nameDrafts.contains(chat.id) && !workspace.hasChange(in: chat.id) && workspace.turnSelections[chat.id] == nil &&
            workspace.projectSelections[chat.id] == nil && workspace.files.targets[chat.id] == nil
    }

    private func followUpTarget(_ task: RunSummary) -> ChatFollowUpTarget? {
        guard plainTextOnly, modelPrompt == .ready else { return nil }
        if let homeEdit {
            guard homeEdit.chatID == chat.id, homeEdit.taskID == task.id, homeEdit.route == route,
                  homeEdit.current(in: workspace) else { return nil }
            return homeEdit
        }
        return ChatFollowUpTarget(task: task, chat: chat, state: workspace.state,
                                  workspaceID: workspace.currentWorkspaceID, route: route)
    }

    private var composer: some View {
        let approval = workspace.submissionApproval(for: chat)
        // Both entry points use the task shown with this draft, even if it ends
        // between processing the key event and starting the request.
        let active = activeTask
        let idle = active == nil && pendingReply == nil
        let target = active.flatMap(followUpTarget)
        let mode = followUpMode
        // A host restriction must never silently turn Return into Queue.
        let available = target?.allows(mode) == false ? mode.other : mode
        let submit: (ChatFollowUpMode) -> Void = { choice in
            if active != nil { sendFollowUp(to: target, mode: choice) }
            else if idle && homeEdit == nil { sendDraft(approval) }
        }
        return ChatComposerCard(focused: editor.isFocused) {
            if workspace.approvalMode(for: chat) == .delegate { ReviewerNotice(workspace: workspace) }
            if let selection = workspace.projectSelections[chat.id] {
                HStack {
                    Image(systemName: "folder.badge.gearshape")
                    if staleProjectCheck {
                        Text(L10n.text("Review the project check and select it again.")).foregroundStyle(DesktopWarning())
                    } else {
                        Text(selection.runCheck ? L10n.text("Run check.sh") : L10n.text("Inspect check.sh"))
                        if let report = selection.report { Text(verbatim: report).lineLimit(1) }
                    }
                    Button(L10n.text("Clear")) { workspace.projectSelections[chat.id] = nil }
                        .desktopLink().disabled(workspace.isWorking)
                }.desktopUIFont(.caption)
            }
            if workspace.hasRetiredName(in: chat.id) {
                NameDraftWarning(workspace: workspace, draft: chat.id, model: changedRoute || route == nil ? nil : selectedModel)
            } else if workspace.hasChange(in: chat.id) || workspace.turnSelections[chat.id] != nil || sources.mention != nil ||
                documentRequest.wrappedValue?.chatID == chat.id {
                ChatTurnBar(workspace: workspace, chat: chat, target: turnTarget, sources: sources,
                            editor: editor, document: documentRequest,
                            sharedConfirmed: inlineChoice.active && !inlineChoiceExpired) { target in
                    reviewContext(review: target)
                }
            }
            if !policyAllowsDraft, !draft.isEmpty, interruptedSubmission == nil, workspace.pendingFollowUps[chat.id] == nil {
                Text(verbatim: Workspace.inputPolicyNotice)
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-input-policy")
            }
            if let materialIssue {
                Text(verbatim: materialIssue).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-material-issue")
            }
            if let target = workspace.files.targets[chat.id] {
                Button { workspace.files.targets[chat.id] = nil } label: {
                    Label(workspace.deviceLabel(target),systemImage:"xmark.circle")
                }.desktopLink()
                    .disabled(workspace.isWorking)
                    .accessibilityLabel(L10n.text("Clear target device"))
                    .accessibilityValue(workspace.deviceLabel(target))
            }
            if let turn = workspace.files.board.turns.first(where:{ $0.chat == chat.id }),
               turn.action != nil || turn.clarify || workspace.files.board.tickets.contains(where:{ $0.basis.run == turn.id }) {
                Button { editor.save(); devicePanel = true } label: {
                    Label(turn.clarify ? L10n.text("Which device should handle these files?") : L10n.text("Review device files"),
                          systemImage:"folder.badge.gearshape")
                }.desktopLink()
            }
            if homeEdit == nil, protection.wrappedValue.active {
                Button(draft.isEmpty ? ccText("Finish reviewing empty draft", "结束空草稿复核") :
                        ccText("Keep draft on this Mac", "将草稿留在本机")) {
                    guard !workspace.isWorking, protection.wrappedValue.active else { return }
                    if !draft.isEmpty { originals.wrappedValue.append(protection.wrappedValue.copy(draft)) }
                    // Putting this comparison aside must not move its
                    // one-turn permission to a different message.
                    if workspace.turnSelections[chat.id]?.isolatedComparison == true {
                        workspace.clearSources(in: chat.id)
                    }
                    draft = ""
                    protection.wrappedValue.release()
                }
                .desktopLink()
                .disabled(workspace.isWorking || workspace.pendingSubmission(in: chat.id) != nil)
                .accessibilityIdentifier("comparison-keep-draft")
            } else if idle, homeEdit == nil, draft.isEmpty, draftAttachments.isEmpty, !originals.wrappedValue.isEmpty {
                Button(ccText("Restore original draft including unsent text", "取回本机原稿（含未发送内容）")) {
                    guard draft.isEmpty, pendingReply == nil, !originals.wrappedValue.isEmpty else { return }
                    let restored = originals.wrappedValue.removeLast()
                    protection.wrappedValue.restore(restored)
                    composerText.wrappedValue = restored.text
                }
                .desktopLink()
                .disabled(workspace.isWorking)
                .accessibilityIdentifier("comparison-restore-original")
            }
            if !draftAttachments.isEmpty { draftAttachmentList }
            if let attachmentWarning {
                Text(attachmentWarning)
                    .desktopUIFont(.caption)
                    .foregroundStyle(DesktopSecondary())
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let homeEdit { homeTaskNotice(homeEdit, current: target == homeEdit) }
            if let delivery = workspace.pendingFollowUps[chat.id], !sendingFollowUp {
                recovery(for: delivery, target: target)
            } else if let initial = interruptedSubmission {
                initialMessageNotice(request: initial.request, receipt: initial.receipt)
            } else if !workspace.isWorking, workspace.pendingComparison(in: chat.id),
                      let initial = workspace.pendingSubmission(in: chat.id) {
                // The same scope may be retried after readback. A different
                // message needs the previous delivery explicitly resolved.
                initialMessageNotice(request: initial.request, receipt: initial.receipt)
            } else if homeEdit != nil && target == nil {
                EmptyView()
            } else if protection.wrappedValue.active && !idle {
                Text(verbatim: ccText("Review this draft after the current reply finishes, or keep it on this Mac to send a different follow-up.",
                                      "请等当前回复结束后再复核这份草稿，或先留在本机再补充其他内容。"))
                    .desktopUIFont(.callout)
                    .accessibilityIdentifier("comparison-await-reply")
            } else if draftNeedsReview && (idle || active != nil) {
                changedDestination(DraftDestination(active))
            } else {
                if let rejectedFollowUp {
                    let offer = rejectedFollowUp.target == target ? rejectedFollowUp.offer : nil
                    let label = offer.map { L10n.lookup($0.rawValue) } ?? L10n.text("Message not sent. Your draft was kept.")
                    Text(verbatim: label)
                        .desktopUIFont(.callout)
                        .foregroundStyle(DesktopWarning())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel(label)
                        .accessibilityIdentifier("chat-follow-up-rejected")
                }
                if sendingFollowUp || active != nil {
                    followUpNotice(target, mode: mode)
                } else if pendingReply != nil {
                    Text(L10n.text("Waiting to process the next queued message."))
                        .desktopUIFont(.caption)
                        .foregroundStyle(DesktopSecondary())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("chat-follow-up-waiting")
                }
            }
            ChatComposerInput(
                text: composerText, placeholder: target == nil ? L10n.text("Message Aides ...") : available.placeholder,
                fontSize: typography.contentSize, send: { submit(mode) },
                sendAlternate: { submit(mode.other) }, focus: editor,
                sources: homeEdit == nil && active == nil && turnTarget != nil && !messageOnly && !toolSelected ? sources : nil,
                presentSelection: { editor.save(); textRequest = $0 }
            )
                .sheet(item: $textRequest, onDismiss: editor.restore) { SelectionSheet(request: $0) }
                .onChange(of: draft) { textRequest = nil; rejectedFollowUp = nil }
                .padding(.vertical, 4)
                .padding(.horizontal, 3)
            if modelPrompt == .ready, let selectedModel, homeEdit == nil || target != nil {
                modelDestination(selectedModel, canChoose: idle)
            } else if deviceOnly.wrappedValue {
                thisMacToggle
            }
            ChatComposerToolbar(minimumModelWidth: typography.uiSize * 7.5) {
                HStack(spacing: 2) {
                    if homeEdit == nil {
                        attachmentMenu
                        contextButton
                        ApprovalMenu(workspace: workspace, chat: chat, model: selectedModel)
                    }
                }
                if modelPrompt.showsPicker {
                    modelPicker.disabled(homeEdit != nil)
                } else {
                    // Preserve the three layout slots while setup owns the only model actions.
                    Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                }
                if homeEdit == nil || target != nil {
                    sendButton(approval, active: active, mode: mode, target: target)
                } else {
                    Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                }
            }
        }
    }

    private var thisMacToggle: some View {
        Toggle(isOn: deviceOnly) {
            Text(verbatim: ccText("Run this message’s model on this Mac only", "本条模型仅在这台 Mac 运行"))
                .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.checkbox)
        .desktopUIFont(.caption)
        .disabled(workspace.isWorking || sendingFollowUp)
        .accessibilityIdentifier("chat-model-this-mac-only")
    }

    private func modelDestination(_ model: ModelProfile, canChoose: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    destinationLabel(model)
                    if homeEdit == nil { thisMacToggle }
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 5) {
                    destinationLabel(model)
                    if homeEdit == nil { thisMacToggle }
                }
            }
            if !locationBlocked && !workspace.runsOnThisMac(model.kind) {
                Text(verbatim: ccText(
                    "Your selections control where this goes. Wording in the message won’t change them.",
                    "处理位置和接收范围以这里的选择为准。正文里的限制不会更改这些设置。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-model-destination-scope")
            }
            if locationBlocked {
                Text(verbatim: workspace.locationConflict)
                    .desktopUIFont(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-model-location-conflict")
                if canChoose && workspace.isLocalMode && availableModels.contains(where: { $0.kind.isLocal }) {
                    Button(ccText("Choose a local model", "选择本机模型")) { showModelPicker() }
                        .buttonStyle(.link)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func destinationLabel(_ model: ModelProfile) -> some View {
        Label {
            Text(verbatim: workspace.modelDestination(model))
        } icon: {
            Image(systemName: model.kind.isLocal ? "desktopcomputer" : "cloud")
        }
        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("chat-model-destination")
    }

    private func showModelPicker() {
        editor.save()
        modelDialog = ChatSession(workspace)
    }

    private var modelPicker: some View {
        let model = modelPrompt == .ready ? selectedModel : nil
        let title = model?.localPickerName ?? L10n.text("Choose model")
        return ChatToolbarSelector(title: title) { showModelPicker() }
        .help(model.map { "\($0.localPickerName)\n\(workspace.state.billingLabel(for: $0))" } ?? L10n.text("Choose a model before sending"))
        .accessibilityLabel(L10n.text("Chat model"))
        .accessibilityValue(model.map { L10n.text("\($0.localPickerName), \(workspace.state.billingLabel(for: $0))") } ?? L10n.text("Not selected"))
        .accessibilityIdentifier("chat-model-button")
        .disabled(workspace.isWorking || ChatSession(workspace) == nil)
    }

    static func sendLabel(for model: ModelProfile?) -> String {
        guard let model else { return L10n.text("Send") }
        return model.kind.isLocal ? L10n.text("Send to local model \(model.localPickerName)") :
            L10n.text("Send this message and approved context to \(model.name) in the cloud once")
    }

    private func changedDestination(_ shown: DraftDestination) -> some View {
        HStack {
            Text(verbatim: ccText("The task changed while you were drafting.", "起草时任务已变化，请确认发送目标。"))
            Button(shown.task == nil ? ccText("Use as a new message", "改为新消息") :
                       ccText("Use the current task", "改为当前任务")) {
                guard shown == DraftDestination(pendingReply) else { return }
                destination.wrappedValue = shown
            }
            .desktopLink()
            .disabled(workspace.isWorking || ChatSession(workspace) == nil)
            .accessibilityIdentifier("chat-draft-retarget")
        }
        .desktopUIFont(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // With no active task or known receipt, keep the ordinary retry path:
    // it rechecks the original request ID before issuing any new POST.
    private var interruptedSubmission: (request: UUID, receipt: Message?)? {
        guard !workspace.isWorking, let send = workspace.pendingSubmission(in: chat.id),
              pendingReply != nil || send.receipt != nil else { return nil }
        return send
    }

    private func initialMessageNotice(request: UUID, receipt: Message?) -> some View {
        let retain = workspace.retainedComparison(in: chat.id, request: request, matches: draft) && draftAttachments.isEmpty
        let sent = receipt?.text == draft.trimmed && (receipt?.attachments ?? []).isEmpty && draftAttachments.isEmpty
        let label = retain ? ccText("Keep original on this Mac", "将原稿留在本机") :
            (sent ? ccText("Clear sent draft", "清除已发送的草稿") : L10n.text("Dismiss check"))
        return HStack {
            Text(verbatim: receipt == nil
                ? ccText("Check whether your previous message arrived before sending again.",
                         "上条消息送达情况不明，请先核对聊天记录。")
                : ccText("Your previous message was received.", "主机已收到上条消息。"))
            Button(label) {
                if retain {
                    guard draftAttachments.isEmpty,
                          workspace.retainedComparison(in: chat.id, request: request, matches: draft),
                          workspace.dismissSubmission(in: chat.id, request: request) else { return }
                    originals.wrappedValue.append(protection.wrappedValue.copy(draft))
                    draft = ""
                    protection.wrappedValue.release()
                } else {
                    guard workspace.dismissSubmission(in: chat.id, request: request) else { return }
                    if sent, receipt?.text == draft.trimmed, draftAttachments.isEmpty {
                        draft = ""
                        protection.wrappedValue.release()
                    }
                }
            }
            .desktopLink()
            .help(L10n.text("This does not cancel a message the host already received."))
            .accessibilityIdentifier("chat-submission-resolve")
        }
        .desktopUIFont(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func recovery(for delivery: ChatFollowUpDelivery, target: ChatFollowUpTarget?) -> some View {
        let connected = ChatSession(workspace) != nil
        let owner = delivery.editor === homeDraft
        let same = owner && (homeDraft == nil || homeDraft?.pending == delivery.id) &&
            delivery.target.homeTask == homeEdit?.homeTask && delivery.matches(draft, in: chat)
        return VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text("Check the previous follow-up before sending again."))
            HStack(spacing: 12) {
                Button(L10n.text("Check delivery")) {
                    Task {
                        if await workspace.checkFollowUp(delivery), delivery.target.homeTask == nil {
                            clearAttempt(delivery)
                        }
                    }
                }
                .disabled(!connected)
                .accessibilityIdentifier("chat-follow-up-check")
                if same, target == delivery.target, !delivery.confirmed(in: workspace.state) {
                    Button(L10n.text("Retry")) {
                        sendFollowUp(to: target, mode: delivery.mode, retryID: delivery.id)
                    }
                    .disabled(!connected)
                    .accessibilityIdentifier("chat-follow-up-retry")
                }
                if owner {
                    Button(same ? L10n.text("Discard draft") : L10n.text("Dismiss check")) {
                        if workspace.discardFollowUp(delivery), same { clearAttempt(delivery) }
                    }
                    .help(L10n.text("This does not cancel a message the host already received."))
                    .accessibilityIdentifier("chat-follow-up-discard")
                }
            }
            .disabled(workspace.isWorking)
            .desktopLink()
        }
        .desktopUIFont(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func clearAttempt(_ delivery: ChatFollowUpDelivery) {
        rejectedFollowUp = nil
        if delivery.target.homeTask == homeEdit?.homeTask, delivery.matches(draft, in: chat) { draft = "" }
    }

    private func homeTaskNotice(_ edit: ChatFollowUpTarget, current: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if current, let source = edit.homeTask {
                let name = chatTitle(chat)
                let device = workspace.deviceLabel(source.origin)
                Text(L10n.text("The task submitted from \(device) is running in “\(name)”."))
            } else if !sendingFollowUp && workspace.pendingFollowUps[chat.id] == nil {
                Text(workspace.home.isRechecking ? L10n.text("Checking the workspace…") :
                        L10n.text("This task changed or is unavailable. Check it again in Home."))
                    .foregroundStyle(DesktopWarning())
            }
            Button(L10n.text("Cancel editing and return to Home")) { finishHomeEdit(false) }
                .desktopLink()
                .disabled(sendingFollowUp || workspace.isWorking || workspace.pendingFollowUps[chat.id] != nil)
                .accessibilityIdentifier("home-task-edit-cancel")
        }
        .desktopUIFont(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func followUpNotice(_ target: ChatFollowUpTarget?, mode: ChatFollowUpMode) -> some View {
        let message: String
        if sendingFollowUp {
            message = L10n.text("Waiting for delivery confirmation…")
        } else if ChatSession(workspace) == nil {
            message = L10n.text("Reconnect to send a follow-up.")
        } else if let notice = activeTask?.agentToolNotice {
            message = notice
        } else if !workspace.state.supportsChatFollowUps || workspace.currentWorkspaceID == nil {
            message = L10n.text("Update the host to send follow-ups, or wait for this task to finish.")
        } else if !plainTextOnly {
            message = L10n.text("Clear attachments and selections to send a text follow-up.")
        } else if target == nil {
            message = L10n.text("Follow-ups are unavailable for this task or message.")
        } else if target?.allows(mode) == false {
            message = mode.other.sendLabel + " ⌘↩"
        } else {
            message = mode.sendLabel + " ↩"
        }
        return Text(verbatim: message).desktopUIFont(.caption)
            .foregroundStyle(DesktopSecondary())
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("chat-follow-up-notice")
    }

    @ViewBuilder private func sendButton(_ approval: ChatSubmissionApproval, active: RunSummary?,
                                         mode: ChatFollowUpMode, target: ChatFollowUpTarget?) -> some View {
        if let active {
            let session = ChatSession(workspace)
            ChatFollowUpButtons(mode: mode, canSend: target != nil && canSendFollowUp(retryID: nil),
                                canStop: session != nil && !workspace.isWorking, allowedModes: active.followUpModes,
                                showMode: homeEdit != nil) {
                sendFollowUp(to: target, mode: $0)
            } stop: {
                Task {
                    guard let session, ChatSession(workspace) == session,
                          let current = activeTask, current.id == active.id,
                          current.followUpAttemptID == active.followUpAttemptID else { return }
                    await workspace.cancel(active.id)
                }
            }
        } else {
            let title = Self.sendLabel(for: modelPrompt == .ready ? selectedModel : nil)
            Button {
                sendDraft(approval)
            } label: {
                Image(systemName: "paperplane.fill").desktopUIFont(.title3, weight: .semibold)
            }
            .buttonStyle(ChatSendButtonStyle())
            .accessibilityIdentifier("chat-send-draft")
            .accessibilityLabel(title)
            .help(title)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!canSendDraft)
        }
    }

    private var contextButton: some View {
        Button { reviewContext() } label: {
            Image(systemName: "book.and.wrench")
                .desktopUIFont(.title3).frame(width: 28, height: 28).contentShape(.rect)
        }
        .buttonStyle(ChatToolbarButtonStyle())
        .disabled(workspace.isWorking || turnTarget == nil)
        .help(ccText("Context for next message\n/ for skills, @ for sources", "下一条消息的上下文\n输入 / 选择技能，输入 @ 选择来源"))
        .accessibilityLabel(L10n.text("Context for next message"))
    }

    private var attachmentMenu: some View {
        Button { showsFilesMenu.toggle() } label: {
            Image(systemName: "plus")
                .desktopUIFont(.headline, weight: .medium)
                .frame(width: 30, height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(ChatToolbarButtonStyle())
        .help(ccText("Attachments and devices", "附件与设备"))
        .accessibilityLabel(ccText("Attachments and devices", "附件与设备"))
        .disabled(workspace.isWorking || isPickingFiles || messageOnly || toolSelected)
        .background { WorkspaceWindowAnchor(owner: attachmentOwner).allowsHitTesting(false).accessibilityHidden(true) }
        .accessibilityIdentifier("chat-attachments")
        .onChange(of: workspace.connectionRevision) { showsFilesMenu = false }
        .onChange(of: chat.archivedAt) { showsFilesMenu = false }
        .sheet(item: $projectAccess, onDismiss: editor.restore) { ProjectEditFolderSheet(workspace: workspace, context: $0) }
        .sheet(isPresented: $devicePanel, onDismiss: editor.restore) { DeviceFilePanel(workspace: workspace, chat: chat) }
        .sheet(isPresented: $importingJUnit, onDismiss: editor.restore) { ChatJUnitImportSheet() }
        .desktopPopover(isPresented: $showsFilesMenu, width: 294) {
            VStack(alignment: .leading, spacing: 8) {
                TargetPicker(workspace: workspace, chat: chat) { showsFilesMenu = false }
                if ChatPresentationMode.enabled {
                    ChatComponentEntryButton { showsFilesMenu = false }
                }
                Button { editor.save(); showsFilesMenu = false; devicePanel = true } label: {
                    Label(L10n.text("Device files"), systemImage: "folder")
                }.desktopLink()
                if composition == nil, let project = workspace.project(for: chat), let area = project.areaID {
                    Button {
                        guard let access = ProjectEditFolderContext(workspace, project: project.id, area: area, chat: chat.id)
                        else { return }
                        editor.save()
                        showsFilesMenu = false
                        projectAccess = access
                    } label: {
                        Label(ccText("Project file access…", "项目文件权限…"), systemImage: "folder.badge.gearshape")
                    }.desktopLink()
                        .disabled(ChatSession(workspace) == nil || workspace.isPreview)
                        .accessibilityIdentifier("chat-project-file-access")
                }
                if ChatPresentationMode.enabled {
                    if composition == nil {
                        ChatCanvasImportButton(workspace: workspace, chat: chat, owner: attachmentOwner) { showsFilesMenu = false }
                    }
                    Divider()
                    ChatLocalDocumentButton(owner: attachmentOwner, close: { showsFilesMenu = false })
                    ChatJUnitImportButton { editor.save(); showsFilesMenu = false; importingJUnit = true }
                }
                Divider()
                Button {
                    showsFilesMenu = false
                    Task { await pickFiles() }
                } label: {
                    Label(L10n.text("Images and Files"), systemImage: "paperclip")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .desktopLink()
                .disabled(!canPickFiles)
                .help(L10n.text("Choose local images or files"))
                if !canPickFiles {
                    Text(L10n.text("Choose an available local model to send attachments."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            }
        }
    }

    private var canPickFiles: Bool {
        !messageOnly && !toolSelected && chat.archivedAt == nil && turnTarget != nil && selectedModel?.supportsLocalFiles == true
    }

    private var attachmentWarning: String? {
        ChatSendCheck.attachments(draftAttachments, model: selectedModel)
    }

    private var draftAttachmentList: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(draftAttachments) { attachment in
                    HStack(spacing: 6) {
                        if ChatPresentationMode.enabled, attachment.image != nil {
                            ChatDraftThumbnail(attachment: attachment)
                            Text(verbatim: attachment.reviewTitle(in:draftAttachments)).lineLimit(1)
                        } else {
                            Label(attachment.reviewTitle(in:draftAttachments), systemImage: attachment.label.icon)
                                .lineLimit(1)
                            if ChatPresentationMode.enabled, attachment.keepSnapshot == true {
                                Image(systemName: "pin.fill")
                                    .help(L10n.text("Keep file snapshots in this chat"))
                                    .accessibilityLabel(L10n.text("Keep file snapshots in this chat"))
                            }
                        }
                        Button {
                            draftAttachments = attachment.removingReview(from: draftAttachments)
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.plain)
                        .help(attachment.reviewGroup == nil ? L10n.text("Remove \(attachment.name)") : L10n.text("Remove this excerpt and its images"))
                        .accessibilityLabel(attachment.reviewGroup == nil ? L10n.text("Remove \(attachment.name)") : L10n.text("Remove this excerpt and its images"))
                        .disabled(workspace.isWorking || isPickingFiles)
                    }
                    .desktopUIFont(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(palette.shade.color, in: .rect(cornerRadius: 6))
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func pickFiles() async {
        guard canPickFiles, !isPickingFiles, let captured = turnTarget, let model = selectedModel else { return }
        isPickingFiles = true
        defer { isPickingFiles = false }
        do {
            if var selected = try await ChatFilePicker.select(
                keeping: draftAttachments, supportsImages: model.acceptsLocalImages,
                contentSize: typography.contentSize, draftCost: ContextPurpose.estimatedCost(draft), contextLength: model.contextLength,
                in: attachmentOwner.window,
                current: { captured == turnTarget && canPickFiles }
            ), captured == turnTarget, canPickFiles {
                for index in selected.indices.dropFirst(draftAttachments.count) {
                    selected[index].reviewRecipient = .init(model)
                }
                draftAttachments = selected
            }
        } catch {
            guard captured == turnTarget, canPickFiles else { return }
            workspace.error = L10n.lookup(error.localizedDescription)
        }
    }

    private var policyAllowsDraft: Bool {
        workspace.acceptsInput(activeTask == nil ? workspace.turnSelections[chat.id] : nil)
    }

    private var canSendDraft: Bool {
        policyAllowsDraft && !locationBlocked && homeEdit == nil && workspace.isConnected && !workspace.isConnectionBusy && workspace.connectionError == nil &&
            workspace.pendingFollowUps[chat.id] == nil && interruptedSubmission == nil && !draftNeedsReview &&
            !workspace.isWorking && pendingReply == nil && !sendingFollowUp && !isPickingFiles && !draft.trimmed.isEmpty &&
            modelPrompt == .ready && contextReady && attachmentWarning == nil && !staleProjectCheck
    }

    private func canSendFollowUp(retryID: UUID?) -> Bool {
        workspace.acceptsCurrentInput && !locationBlocked && workspace.pendingFollowUps[chat.id]?.id == retryID && interruptedSubmission == nil && !draftNeedsReview &&
            !sendingFollowUp && !workspace.isWorking && ChatSession(workspace) != nil &&
            plainTextOnly && !draft.trimmed.isEmpty
    }

    private func sendFollowUp(to target: ChatFollowUpTarget?, mode: ChatFollowUpMode, retryID: UUID? = nil) {
        guard let target, target.allows(mode), target.current(in: workspace),
              target.homeTask == homeEdit?.homeTask,
              canSendFollowUp(retryID: retryID), followUpReview == nil, let session = ChatSession(workspace),
              editor.field?.hasMarkedText() != true else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown && event.isARepeat { return }
        if let issue = workspace.processingIssue(provider: target.route.kind, thisMacOnly: deviceOnly.wrappedValue) {
            workspace.error = issue
            return
        }
        if !target.route.kind.isLocal {
            guard let review = ChatFollowUpReview(target: target, mode: mode, text: draft.trimmed,
                                                  session: session, retryID: retryID) else {
                workspace.error = L10n.text("Sensitive material was withheld. Remove the details or select a local model.")
                return
            }
            editor.save()
            followUpReview = review
            return
        }
        submitFollowUp(to: target, mode: mode, session: session, retryID: retryID)
    }

    private func canConfirm(_ review: ChatFollowUpReview) -> Bool {
        canSendFollowUp(retryID: review.retryID) && review.session == ChatSession(workspace) &&
            review.matches(review.target, mode: review.mode, text: draft.trimmed) &&
            activeTask.flatMap(followUpTarget) == review.target
    }

    private func submitFollowUp(to target: ChatFollowUpTarget, mode: ChatFollowUpMode, session: ChatSession,
                                review: ChatFollowUpReview? = nil, retryID: UUID? = nil) {
        let original = draft
        let here = deviceOnly.wrappedValue
        sendingFollowUp = true
        rejectedFollowUp = nil
        Task {
            defer { sendingFollowUp = false }
            guard session == ChatSession(workspace), here == deviceOnly.wrappedValue, plainTextOnly else { return }
            var offer: Workspace.FollowUpAlternative?
            let accepted = await workspace.sendFollowUp(original, to: target, mode: mode, review: review,
                                                        retryID: retryID, homeDraft: homeDraft, thisMacOnly: here) {
                offer = $0
            }
            guard draft == original else { return }
            if accepted {
                guard homeDraft == nil || homeDraft?.pending != nil else { return }
                draft = ""
                if here { deviceOnly.wrappedValue = false }
                if homeEdit != nil { finishHomeEdit(true) }
            } else if workspace.pendingFollowUps[chat.id] == nil { rejectedFollowUp = (target, offer) }
        }
    }

    private func canAllowTools(_ review: ChatAgentToolReview) -> Bool {
        guard canSendDraft, !protection.wrappedValue.active, chat.archivedAt == nil,
              review.target == turnTarget, review.approval == workspace.submissionApproval(for: chat),
              review.original.utf8.elementsEqual(draft.utf8),
              review.baseline.matches(workspace.turnSelections[chat.id]),
              let options = sources.options, let selection = workspace.turnSelections[chat.id],
              selection.approvedHostOffer(for: review.target, in: workspace, options: options) == review.offer,
              selection.validHostToolScope(for: review.target, in: workspace.state),
              selection.chatBrowse == nil || ChatBrowseReviewer.unchanged(review.browseReviewer, in: workspace.state),
              workspace.canUseMessageOnly(in: chat.id, attached: !draftAttachments.isEmpty) else { return false }
        return true
    }

    private func canApprove(_ review: ChatComparisonReview) -> Bool {
        canSendDraft && chat.archivedAt == nil && review.target.sameReview(as: turnTarget) &&
            review.approval == workspace.submissionApproval(for: chat) &&
            ChatComparisonReview.supported(by: sources.options, separate: review.supportsSeparateChecks) &&
            review.selection.matches(workspace.turnSelections[chat.id]) && review.localHost == workspace.isLocalMode &&
            workspace.canUseMessageOnly(in: chat.id, attached: !draftAttachments.isEmpty) &&
            review.originalDigest == ChatComparisonReview.digest(draft)
    }

    private func canShare(_ review: ChatSharedSubagentReview) -> Bool {
        canSendDraft && !protection.wrappedValue.active && chat.archivedAt == nil &&
            review.localHost == workspace.isLocalMode && review.approval == workspace.submissionApproval(for: chat) &&
            review.matches(target: turnTarget, original: draft, selection: workspace.turnSelections[chat.id],
                           options: sources.options) &&
            workspace.canUseMessageOnly(in: chat.id, attached: !draftAttachments.isEmpty)
    }

    private func canSendWhole(_ review: ChatWholeReview) -> Bool {
        canSendDraft && chat.archivedAt == nil && review.guardID == protection.wrappedValue.id &&
            review.localHost == workspace.isLocalMode && review.target == turnTarget &&
            review.approval == workspace.submissionApproval(for: chat) &&
            review.original.utf8.elementsEqual(draft.utf8) && review.baseline.matches(workspace.turnSelections[chat.id]) &&
            workspace.canUseMessageOnly(in: chat.id, attached: !draftAttachments.isEmpty)
    }

    private func recipient(_ model: ModelProfile) -> String {
        model.kind.isLocal ?
            ccText("Local model on ", "本地模型运行于") + ModelHost.label(workspace) + " " + model.name :
            ccText("Cloud recipient ", "云端接收方 ") + model.name + "\n" + workspace.state.billingLabel(for: model)
    }

    private var canPreviewChecks: Bool {
        !locationBlocked && homeEdit == nil && pendingReply == nil && !draftNeedsReview && chat.archivedAt == nil &&
            !protection.wrappedValue.active && workspace.pendingFollowUps[chat.id] == nil &&
            workspace.canUseMessageOnly(in: chat.id, attached: !draftAttachments.isEmpty)
    }

    private func previewChecks(_ selection: TurnSelection, _ options: ContextOptions) -> ChatSharedSubagentReview? {
        guard canPreviewChecks, editor.field?.hasMarkedText() != true, let target = turnTarget,
              let selectedModel, ModelContent.classify(draft.trimmed) == .ordinary else { return nil }
        return ChatSharedSubagentReview(original: draft, target: target, approval: workspace.submissionApproval(for: chat),
            selection: selection, options: options, recipient: recipient(selectedModel),
            localHost: workspace.isLocalMode, protection: protection.wrappedValue)
    }

    private var inlineChoiceExpired: Bool {
        guard inlineChoice.active else { return false }
        guard canPreviewChecks, let selectedModel, let target = turnTarget else { return true }
        return !inlineChoice.stillValid(target: target, localHost: workspace.isLocalMode,
            original: draft, recipient: recipient(selectedModel), approval: workspace.submissionApproval(for: chat),
            selection: workspace.turnSelections[chat.id], options: sources.loaded == target ? sources.options : nil)
    }

    private func sendDraft(_ approval: ChatSubmissionApproval) {
        guard canSendDraft, comparisonReview == nil, wholeReview == nil, sharedReview == nil, toolReview == nil,
              let selectedModel else { return }
        var choice = inlineChoice
        inlineChoice.clear()
        if let issue = workspace.processingIssue(provider: selectedModel.kind, thisMacOnly: deviceOnly.wrappedValue) {
            workspace.error = issue
            return
        }
        if toolSelected {
            guard editor.field?.hasMarkedText() != true else { return }
            guard !protection.wrappedValue.active, let target = turnTarget, let options = sources.options,
                  let review = ChatAgentToolReview(original: draft, approval: approval, target: target,
                      workspace: workspace, options: options, attached: !draftAttachments.isEmpty) else {
                workspace.error = ChatAgentToolReview.incompatible
                return
            }
            editor.save()
            toolReview = review
            return
        }
        let checks = workspace.turnSelections[chat.id]?.subagents == true ? ChatCheckReview(draft) : nil
        if case let .pair(pair)? = checks, let selection = workspace.turnSelections[chat.id] {
            guard editor.field?.hasMarkedText() != true else { return }
            protection.wrappedValue.protect()
            // An earlier client cannot attest to the review of duplicate text.
            guard ChatComparisonReview.supported(by: sources.options) else {
                workspace.error = ChatComparisonReview.unsupported
                return
            }
            guard approval.version == nil, approval.draft == nil,
                  let target = turnTarget, selection.isolatedComparison,
                  workspace.canUseMessageOnly(in: chat.id, attached: !draftAttachments.isEmpty) else {
                workspace.error = ccText(
                    "Compare these materials separately from other sources or actions. Your draft was kept.",
                    "请将这两份材料与其他来源或操作分开核对。已保留草稿。")
                return
            }
            editor.save()
            comparisonReview = ChatComparisonReview(
                draft: pair, target: target, approval: approval,
                recipient: recipient(selectedModel),
                supportsSeparateChecks: sources.options?.supportsSeparateChecks == true,
                selection: ChatReviewBaseline(selection), originalDigest: ChatComparisonReview.digest(draft),
                localHost: workspace.isLocalMode)
            return
        }
        if case .invalidPair? = checks {
            workspace.error = ccText(
                "Draft kept. Start the originals on separate lines with I1: and I2: and include text after each label.",
                "草稿已保留。请让两份原文各起一行，分别以 I1: 和 I2: 开头。两个标记后都要有正文。")
            return
        }
        if protection.wrappedValue.active {
            guard let target = turnTarget, editor.field?.hasMarkedText() != true,
                  workspace.canUseMessageOnly(in: chat.id, attached: !draftAttachments.isEmpty),
                  let review = ChatWholeReview(guardID: protection.wrappedValue.id, original: draft,
                      target: target, approval: approval, selection: workspace.turnSelections[chat.id],
                      recipient: recipient(selectedModel), localHost: workspace.isLocalMode,
                      previouslyWithheld: protection.wrappedValue.copy(draft).withheld) else {
                workspace.error = ccText(
                    "Draft kept. To send it whole, clear other sources and turn off subtasks.",
                    "草稿已保留。若要发送整稿，请取消其他来源并关闭子任务。")
                return
            }
            editor.save()
            wholeReview = review
            return
        }
        if let selection = workspace.turnSelections[chat.id], selection.subagents == true {
            guard editor.field?.hasMarkedText() != true else { return }
            guard let options = sources.options, options.sharedSubagentVersion == 1 else {
                workspace.error = ChatSharedSubagentReview.unsupported
                return
            }
            guard let target = turnTarget else { workspace.error = ChatComparisonReview.changed; return }
            guard workspace.canUseMessageOnly(in: chat.id, attached: !draftAttachments.isEmpty),
                  let review = ChatSharedSubagentReview(original: draft, target: target, approval: approval,
                      selection: selection, options: options, recipient: recipient(selectedModel),
                      localHost: workspace.isLocalMode, protection: protection.wrappedValue) else {
                workspace.error = ccText(
                    "This full message can’t be shared for subtasks. Your draft was kept. Review its recipients and selected actions, or turn off subtasks.",
                    "本条无法按全文分工。已保留草稿，请核对接收范围和所选操作，或关闭子任务。")
                return
            }
            if let grant = choice.take(review), canShare(review) {
                var confirmed = approval
                confirmed.shared = grant
                submitDraft(confirmed)
                return
            }
            editor.save()
            sharedReview = review
            return
        }
        submitDraft(approval)
    }

    private func submitDraft(_ permission: ChatSubmissionApproval) {
        var approval = permission
        approval.thisMacOnly = deviceOnly.wrappedValue
        let marker = protection.wrappedValue
        guard canSendDraft, marker.accepts(approval, original: draft),
              let selectedModel, let session = ChatSession(workspace) else { return }
        sources.mention = nil
        let original = draft
        let message = approval.comparison?.text ?? original.trimmed
        let attachments = draftAttachments
        let chatID = chat.id
        let reviewed = ChatReviewBaseline(workspace.turnSelections[chatID])
        Task {
            guard ChatSession(workspace) == session, canSendDraft, approval.thisMacOnly == deviceOnly.wrappedValue,
                  original.utf8.elementsEqual(draft.utf8),
                  reviewed.matches(workspace.turnSelections[chatID]),
                  marker == protection.wrappedValue, marker.accepts(approval, original: draft) else { return }
            if let composition {
                await composition.send(message, selectedModel, attachments, approval)
                return
            }
            if await workspace.send(
                message, in: chatID, modelID: selectedModel.id, approveCloud: !selectedModel.kind.isLocal,
                attachments: attachments, approval: approval
            ) {
                if approval.comparison?.hasWithheld == true {
                    guard session == ChatSession(workspace) else { return }
                    originals.wrappedValue.append(marker.copy(original))
                }
                if marker == protection.wrappedValue, draft.utf8.elementsEqual(original.utf8) {
                    draft = ""
                    if approval.thisMacOnly && draftAttachments.map(\.id) == attachments.map(\.id) {
                        deviceOnly.wrappedValue = false
                    }
                    if marker.active { protection.wrappedValue.release() }
                }
                if draftAttachments.map(\.id) == attachments.map(\.id) { draftAttachments = [] }
            }
        }
    }
}

struct ChatComposerCard<Content: View>: View {
    @Environment(\.desktopPalette) private var palette
    let focused: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        let card = RoundedRectangle(cornerRadius: 17, style: .continuous)
        VStack(alignment: .trailing, spacing: 10, content: content)
            .padding(12)
            .background(palette.surface.color, in: card)
            .overlay {
                card.strokeBorder(focused ? palette.focus : palette.edge.color, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: 736)
            .padding(.horizontal, 28)
            .padding(.top, 8)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)
    }
}

struct ThinkingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        Group {
            if reduceMotion {
                Text(L10n.text("Thinking")).foregroundStyle(DesktopSecondary())
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    let sweep = timeline.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: 1.8) / 1.8
                    let center = sweep * 1.7 - 0.35
                    let secondary = palette.secondary.color
                    Text(L10n.text("Thinking"))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [secondary, palette.text.color, secondary],
                                startPoint: UnitPoint(x: center - 0.32, y: 0.5),
                                endPoint: UnitPoint(x: center + 0.32, y: 0.5)
                            )
                        )
                }
            }
        }
        .desktopUIFont(.callout, weight: .medium)
    }
}

struct ChatMemoryReview: Identifiable {
    let id = UUID()
    let message: Message
    let excerpt: String?
}

/// Keep selection ownership within a single message. A malformed selection
/// opens a blank review, never a proposal for the whole message.
@MainActor
struct ChatMemoryEntry {
    let fields: NSHashTable<SelectionTextView>
    let review: (String?) -> Void

    func reviewCurrent() {
        let selected = fields.allObjects.filter { field in
            field.window != nil && field.selectedRanges.contains { $0.rangeValue.length > 0 }
        }
        guard let field = selected.first else { review(nil); return }
        guard selected.count == 1, field.actions?.source == nil else { review(""); return }
        review(SelectionMenu.excerpt(field)?.text ?? "")
    }
}

private struct ChatTranscriptMessage: View {
    let workspace: Workspace
    let chat: Chat
    let message: Message
    let streaming: Bool
    let target: ChatMenuTarget
    let results: ChatReplyResultSlot?
    let canReference: Bool
    let canReview: Bool
    let reference: () -> Void
    let remember: (ChatMemoryReview) -> Void
    @Environment(\.desktopTypography) private var typography
    @ViewState private var fields = NSHashTable<SelectionTextView>.weakObjects()
    @ViewState private var sources = ChatSources()

    private var hasWithdrawnSource: Bool {
        !sources.allowsCopy(message, in: workspace)
    }

    private var memory: ChatMemoryEntry? {
        guard !streaming, !hasWithdrawnSource, message.role != .system, message.privateReplyExpiry == nil,
              message.handoff == nil, target.session != nil else { return nil }
        return ChatMemoryEntry(fields: fields) { excerpt in
            guard !hasWithdrawnSource, target.current(in: workspace, message: message) else { return }
            remember(ChatMemoryReview(message: message, excerpt: excerpt))
        }
    }

    var body: some View {
        let metrics = ChatReadingMetrics(typography)
        ChatReadingStack(metrics: metrics) {
            ChatMessageView(workspace: workspace, chat: chat, message: message, isPreview: streaming, results: results)
        }
        .environment(\.chatMemoryEntry, memory)
        .environment(\.chatSources, sources)
        .chatSelectionGroup(message.id)
        .accessibilityActions {
            if message.isUser, let memory {
                Button(L10n.text("Remember…"), action: memory.reviewCurrent)
            }
        }
        .contextMenu {
            if let memory {
                Button(message.isUser ? ccText("Memory and automatic context…", "记忆与自动上下文…") :
                    L10n.text("Remember…"), action: memory.reviewCurrent)
                if canReference {
                    Button(L10n.text("Reference one message")) {
                        guard !hasWithdrawnSource, target.current(in: workspace, message: message) else { return }
                        reference()
                    }.disabled(!canReview)
                }
            }
        }
        if !streaming, message.handoff == nil, message.role == .assistant, message.privateReplyExpiry == nil {
            if let task = results?.progress?.task, task.projectEditAccessNeeded == true {
                ProjectEditAccessPrompt(workspace: workspace, chat: chat, reply: message, task: task)
                    .padding(.top, metrics.actionsGap)
            }
            if ChatPresentationMode.enabled {
                UsedContext(workspace: workspace, message: message, sources: sources)
                    .environment(\.chatSources, sources)
            }
            HStack(alignment: .top, spacing: 6) {
                ChatCopyButton(value: ChatReplyCopy.text(for: message), label: L10n.text("Copy reply"),
                               canCopy: { target.current(in: workspace, message: message) && !hasWithdrawnSource })
                    .disabled(hasWithdrawnSource)
                if let memory {
                    Button(L10n.text("Remember…"), action: memory.reviewCurrent)
                        .desktopLink().desktopUIFont(.callout).frame(minHeight: 28)
                        .accessibilityIdentifier("chat-remember")
                }
                if ChatPresentationMode.enabled {
                    ChatProjectEditButton(workspace: workspace, chat: chat, message: message)
                }
            }
            .padding(.top, metrics.actionsGap)
        }
    }
}

private struct ChatMessageView: View {
    let workspace: Workspace
    let chat: Chat
    let message: Message
    let isPreview: Bool
    let results: ChatReplyResultSlot?

    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        Group {
            if let handoff = message.handoff, !isPreview {
                ChatHandoffRow(workspace: workspace, chat: chat, messageID: message.id, notice: handoff)
            } else if message.isUser {
                let rows = ChatAttachmentRows(message: message, streaming: isPreview)
                let metrics = ChatReadingMetrics(typography)
                if !message.text.isEmpty || !rows.labels.isEmpty {
                    ChatQuestionLayout(metrics: metrics) {
                        VStack(alignment: .leading, spacing: 6 * metrics.scale) {
                            if !message.text.isEmpty {
                                SelectionText(message.text, style: .bubble, foreground: palette.bubble.foreground)
                            }
                            ForEach(rows.labels) { attachment in
                                Label(attachment.name, systemImage: attachment.icon)
                                    .desktopUIFont(.caption)
                                    .lineLimit(1)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, metrics.bodySize)
                        .padding(.vertical, metrics.bubbleVerticalInset)
                        .foregroundStyle(palette.bubble.foreground)
                        .background(palette.bubble.background, in: .rect(cornerRadius: metrics.bubbleRadius))
                    }
                }
                if let snapshots = rows.snapshots {
                    ChatMessageBlocks(workspace: workspace, chat: chat, message: message, presentation: snapshots)
                }
            } else if message.role == .assistant {
                switch ChatReplyBody(message, streaming: isPreview) {
                case .literal(let text):
                    ChatDurableText(text: text)
                case .markdown(let source, let transient):
                    // Drafts and private messages never enter a block renderer or shared cache.
                    ChatMarkdownView(source: source, streaming: transient)
                    if !transient, let results { results }
                    if !isPreview, let expiry = message.privateReplyExpiry, expiry > .now {
                        ChatPrivateComponentCards(workspace: workspace, chat: chat, message: message)
                    }
                case .blocks(let presentation):
                    ChatMessageBlocks(workspace: workspace, chat: chat, message: message, presentation: presentation,
                                      results: results)
                }
            } else {
                SelectionText(systemMessageText,style:.message)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .help(isPreview ? L10n.text("Receiving a reply") : message.createdAt.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().locale(L10n.locale)))
    }

    private var systemMessageText: String {
        let text = message.text
        if text.hasPrefix("Scheduled: ") {
            return L10n.text("Scheduled: \(text.dropFirst("Scheduled: ".count))")
        }
        if text.hasPrefix("Computer Use: ") {
            return L10n.text("Computer Use: \(text.dropFirst("Computer Use: ".count))")
        }
        guard message.notificationKind == .sourceUpdate else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let header = lines.first,
              header.hasPrefix("["), header.hasSuffix(" file changes"),
              let separator = header.range(of: "] ", options: .backwards),
              let count = Int(header[separator.upperBound...].dropLast(" file changes".count)) else {
            return L10n.lookup(text)
        }
        let project = header[header.index(after: header.startIndex)..<separator.lowerBound]
        let summary = L10n.text("[\(project)] \(count) file changes")
        let changes = lines.dropFirst().map { line -> String in
            if line.hasPrefix("Added: ") { return L10n.text("Added: \(line.dropFirst("Added: ".count))") }
            if line.hasPrefix("Changed: ") { return L10n.text("Changed: \(line.dropFirst("Changed: ".count))") }
            if line.hasPrefix("Removed: ") { return L10n.text("Removed: \(line.dropFirst("Removed: ".count))") }
            return String(line)
        }
        return ([summary] + changes).joined(separator: "\n")
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}


private extension ChatAttachmentLabel {
    var icon: String {
        if isImage == true { return "photo" }
        return kind == .folder ? "folder" : "doc"
    }
}

#if DEBUG
#Preview("New chat") {
    WorkspaceCanvas(page: .compose(.home))
}

#Preview("Chat with messages") {
    WorkspaceCanvas(page: .chat(CanvasExamples.homeChat.id))
}

#Preview("Project chat") {
    WorkspaceCanvas(location: .area(CanvasExamples.area.id), page: .chat(CanvasExamples.projectChat.id))
}
#endif
