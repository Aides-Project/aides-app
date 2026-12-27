import AidesCore
import SwiftUI

struct ChatView: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let chat: Chat
    @Binding var draft: String
    @Binding var draftAttachments: [ChatFileAttachment]
    let composition: Composition?
    var manageModels: (ChatModelSetup) -> Void = { _ in }
    var documentRequest: Binding<ChatDocumentRequest?> = .constant(nil)
    var chatJump: Binding<ChatMessageJump?> = .constant(nil)

    @ViewState private var modelDialog: ChatSession?
    @ViewState private var nextSetup: (action: ChatModelSetup, session: ChatSession)?
    @ViewState private var editor = ChatComposerFocus()
    @ViewState private var sources = ChatTurnSources()
    @ViewState private var contextRequest: ContextRequest?

    private struct ContextRequest: Identifiable {
        let id = UUID()
        let target: ChatTurnTarget
        let reference: Message?
        let review: TurnReview?
    }

    private func reviewContext(reference: Message? = nil, review: TurnReview? = nil) {
        guard let turnTarget, chat.archivedAt == nil, !workspace.isWorking else { return }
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

    private var contextReady: Bool {
        documentRequest.wrappedValue?.chatID != chat.id &&
            (workspace.turnSelections[chat.id]?.selectedOnly != true ||
             workspace.turnSelections[chat.id]?.hasSelectedMaterial(attachments:!draftAttachments.isEmpty) == true) &&
            sources.checked(workspace.turnSelections[chat.id], for: turnTarget, in: workspace.state)
    }

    struct Composition {
        let selectModel: (UUID) -> Void
        let send: (String, ModelProfile, [ChatFileAttachment], ChatSubmissionApproval) async -> Void
    }

    @Environment(\.desktopTypography) private var typography

    private let chatWidth: CGFloat = 736
    private let headerHeight: CGFloat = 50

    @ViewState private var textRequest: SelectionRequest?
    @ViewState private var remember: ChatMemoryReview?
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
        workspace.state.tasks.first {
            $0.chatID == chat.id && $0.isPendingReply
        }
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
        .onChange(of: route, initial: true) { _, value in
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
        .sheet(item: $remember, onDismiss: editor.restore) { review in
            MemorySettingsView(workspace: workspace, initial: .chat(chat.id), message: review.message, excerpt: review.excerpt)
        }
        .sheet(item: $contextRequest, onDismiss: editor.restore) { request in
            if let selectedModel, request.target == turnTarget, chat.archivedAt == nil {
                ChatContextPicker(workspace: workspace, chat: chat, model: selectedModel, target: request.target,
                                  reference: request.reference, requested: request.review, consume: editor.consume,
                                  attached: !draftAttachments.isEmpty)
            } else {
                VStack(spacing: 12) {
                    Text(L10n.text("Review sources after a model or permission change."))
                    Button(L10n.text("Cancel")) { contextRequest = nil }.buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction)
                }.padding(20)
            }
        }
        .sheet(item: $settingRequest, onDismiss: editor.restore) { request in
            ChatSettingsSheet(workspace: workspace, request: request)
        }
        .modifier(ChatComponentHost(workspace: workspace, chat: chat))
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
                    Button(L10n.text("Skills and references")) {
                        guard target.current(in: workspace) else { return }
                        reviewContext()
                    }
                        .disabled(turnTarget == nil || workspace.isWorking)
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
        let menu = ChatMenuTarget(chat, in: workspace)
        let preview = workspace.replyPreview(for: chat.id)
        let messages = ChatReplyRows.inserting(preview, in: chat.messages)
        let hasPreview = messages.count != chat.messages.count
        let replies = ChatReplyRows(chat: chat, tasks: workspace.state.tasks, origins: workspace.replyOrigins,
                                    workspaceID: ChatPresentationMode.enabled ? workspace.currentWorkspaceID : nil,
                                    project: workspace.state.projects.first { $0.id == chat.projectID })
        let isWaiting = preview == nil && replies.hasDetachedPending
        let turns = ChatTimelineTurns(chat.messages)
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
                            if let error = task.error {
                                VStack(alignment: .leading, spacing: metrics.actionsGap) {
                                    Text(L10n.error(error)).foregroundStyle(DesktopSecondary())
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
                bottomTarget: bottomTarget, lastMessageID: chat.messages.last?.id,
                tail: ChatReplyTail(messages.last), headerHeight: headerHeight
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

    private var composer: some View {
        let approval = workspace.submissionApproval(for: chat)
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
            if workspace.turnSelections[chat.id] != nil || sources.mention != nil ||
                documentRequest.wrappedValue?.chatID == chat.id {
                ChatTurnBar(workspace: workspace, chat: chat, target: turnTarget, sources: sources,
                            editor: editor, document: documentRequest) { target in
                    reviewContext(review: target)
                }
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
            if !draftAttachments.isEmpty { draftAttachmentList }
            if let attachmentWarning {
                Text(attachmentWarning)
                    .desktopUIFont(.caption)
                    .foregroundStyle(DesktopSecondary())
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ChatComposerInput(
                text: $draft, placeholder: L10n.text("Message Aides ..."), fontSize: typography.contentSize,
                send: { sendDraft(approval) }, focus: editor, sources: turnTarget == nil ? nil : sources,
                presentSelection: { editor.save(); textRequest = $0 }
            )
                .sheet(item: $textRequest, onDismiss: editor.restore) { SelectionSheet(request: $0) }
                .onChange(of: draft) { textRequest = nil }
                .padding(.vertical, 4)
                .padding(.horizontal, 3)
            if modelPrompt == .ready, let selectedModel, !selectedModel.kind.isLocal || !workspace.isLocalMode {
                let destination = selectedModel.kind.isLocal ? ModelHost.label(workspace) :
                    workspace.state.billingLabel(for: selectedModel)
                Label {
                    Text(verbatim: selectedModel.kind.isLocal ?
                        ccText("Local model on \(destination)", "本地模型运行于\(destination)") :
                        ccText("Send to \(destination) in the cloud", "发送到云端 \(destination)"))
                } icon: {
                    Image(systemName: selectedModel.kind.isLocal ? "desktopcomputer" : "cloud")
                }
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("chat-model-destination")
            }
            ChatComposerToolbar(minimumModelWidth: typography.uiSize * 7.5) {
                HStack(spacing: 2) {
                    attachmentMenu
                    contextButton
                    ApprovalMenu(workspace: workspace, chat: chat, model: selectedModel)
                }
                if modelPrompt.showsPicker {
                    modelPicker
                } else {
                    // Preserve the three layout slots while setup owns the only model actions.
                    Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                }
                sendButton(approval)
            }
        }
    }

    private var modelPicker: some View {
        let model = modelPrompt == .ready ? selectedModel : nil
        let title = model?.localPickerName ?? L10n.text("Choose model")
        return ChatToolbarSelector(title: title) {
            editor.save()
            modelDialog = ChatSession(workspace)
        }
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

    private func sendButton(_ approval: ChatSubmissionApproval) -> some View {
        let canAct = pendingReply == nil ? canSendDraft : !workspace.isWorking
        let title = pendingReply == nil ? Self.sendLabel(for: modelPrompt == .ready ? selectedModel : nil) : L10n.text("Stop reply")
        return Button {
            if let reply = pendingReply {
                Task { await workspace.cancel(reply.id) }
            } else {
                sendDraft(approval)
            }
        } label: {
            Image(systemName: pendingReply == nil ? "paperplane.fill" : "stop.fill")
                .desktopUIFont(.title3, weight: .semibold)
        }
        .buttonStyle(ChatSendButtonStyle())
        .accessibilityLabel(title)
        .help(title)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!canAct)
    }

    private var contextButton: some View {
        Button { reviewContext() } label: {
            Image(systemName: "book.and.wrench")
                .desktopUIFont(.title3).frame(width: 28, height: 28).contentShape(.rect)
        }
        .buttonStyle(ChatToolbarButtonStyle())
        .disabled(workspace.isWorking || turnTarget == nil)
        .help(ccText("Skills and references\n/ for skills, @ for sources", "技能与引用\n输入 / 选择技能，输入 @ 选择来源"))
        .accessibilityLabel(L10n.text("Skills and references"))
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
        .disabled(workspace.isWorking || isPickingFiles)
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
                        ChatCanvasImportButton(workspace: workspace, chat: chat) { showsFilesMenu = false }
                    }
                    Divider()
                    ChatLocalDocumentButton(close: { showsFilesMenu = false })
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
        chat.archivedAt == nil && turnTarget != nil && selectedModel?.supportsLocalFiles == true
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
                contentSize: typography.contentSize, query: draft, contextLength: model.contextLength,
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

    private var canSendDraft: Bool {
        workspace.isConnected && !workspace.isConnectionBusy && workspace.connectionError == nil &&
            !workspace.isWorking && pendingReply == nil && !isPickingFiles && !draft.trimmed.isEmpty &&
            modelPrompt == .ready && contextReady && attachmentWarning == nil && !staleProjectCheck
    }

    private func sendDraft(_ approval: ChatSubmissionApproval) {
        guard canSendDraft, let selectedModel, let session = ChatSession(workspace) else { return }
        sources.mention = nil
        let original = draft
        let message = original.trimmed
        let attachments = draftAttachments
        let chatID = chat.id
        Task {
            guard ChatSession(workspace) == session, canSendDraft else { return }
            if let composition {
                await composition.send(message, selectedModel, attachments, approval)
                return
            }
            if await workspace.send(
                message, in: chatID, modelID: selectedModel.id, approveCloud: !selectedModel.kind.isLocal,
                attachments: attachments, approval: approval
            ) {
                if draft == original { draft = "" }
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

private struct ChatReplyTail: Equatable {
    let id: UUID?
    let text: String?
    let revision: Int?

    init(_ message: Message?) {
        id = message?.id
        text = ChatPresentationMode.enabled ? message?.text : message.map(ChatPresentationMode.durableText)
        revision = ChatPresentationMode.enabled ? message?.presentation?.revision : nil
    }
}

/// Keep high-frequency geometry and visibility changes local to the scroll
/// view. They must not rebuild the transcript, turn index or reply rows.
private struct ChatTimelineScrolling: ViewModifier {
    let scroll: ScrollViewProxy
    let chat: UUID
    @Binding var jump: ChatMessageJump?
    let turns: ChatTimelineTurns
    let preview: ReplyPreview?
    let bottomTarget: UUID?
    let lastMessageID: UUID?
    let tail: ChatReplyTail
    let headerHeight: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("aides.chatTimeline.bookmarks") private var storedBookmarks = ""
    @ViewState private var followsLatestReply = true
    @ViewState private var isScrollingManually = false
    @ViewState private var visibleMessages: Set<UUID> = []
    @ViewState private var scrollPosition = ScrollPosition(idType: UUID.self)
    @ViewState private var scrollableHeight: CGFloat = 0
    @ViewState private var scrubHeight: CGFloat?

    func body(content: Content) -> some View {
        let hasTimeline = !turns.userMessages.isEmpty
        content
            .onPreferenceChange(ChatOpenBlockKey.self) { open in
                if open { stopFollowing() }
            }
            .contentMargins(.top, headerHeight, for: .scrollContent)
            .contentMargins(.leading, hasTimeline ? ChatTimelineRail.gutter : 0, for: .scrollContent)
            .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.02) { ids in
                visibleMessages = Set(ids)
            }
            .mask(alignment: .top) {
                VStack(spacing: 0) {
                    LinearGradient(
                        // Leave the title and its menu clear, including when a
                        // copy control scrolls behind the title's baseline.
                        stops: [.init(color: .clear, location: 0.65), .init(color: .black, location: 1)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: headerHeight + 14)
                    Color.black
                }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollPosition($scrollPosition)
            .chatReadingAnchor(chat: chat, position: $scrollPosition,
                               enabled: !followsLatestReply && !isScrollingManually && scrubHeight == nil,
                               headerHeight: headerHeight, stopFollowing: stopFollowing)
            .environment(\.chatMarkdownJump, { location in
                stopFollowing()
                scroll.scrollTo(location, anchor: .center)
            })
            .task(id: jump?.id) {
                guard let pending = jump, pending.link.chat == chat else { return }
                followsLatestReply = false
                await Task.yield()
                guard !Task.isCancelled, jump?.id == pending.id else { return }
                scrollPosition.scrollTo(id: pending.link.message, anchor: .center)
                jump = nil
            }
            .onScrollGeometryChange(for: Viewport.self) { geometry in
                Viewport(height: max(0, geometry.contentSize.height - geometry.containerSize.height
                    + geometry.contentInsets.top + geometry.contentInsets.bottom), nearEnd: Self.isNearEnd(geometry),
                         offset: geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { previous, current in
                if previous.height == current.height, previous.nearEnd != current.nearEnd, scrubHeight == nil {
                    // Keyboard, AX and direct clip-view scrolling can change
                    // the offset without delivering a gesture phase.
                    if current.nearEnd {
                        if !followsLatestReply, !isScrollingManually, let bottomTarget,
                           !visibleMessages.contains(bottomTarget) {
                            scrollPosition.scrollTo(id: bottomTarget, anchor: .bottom)
                        }
                        followsLatestReply = true
                    } else {
                        // A direct jump to the beginning must displace the
                        // pinned edge. Elsewhere leave native offsets alone.
                        if !isScrollingManually, current.offset <= headerHeight, scrollPosition.edge == .bottom {
                            scrollPosition.scrollTo(y: current.offset)
                        }
                        stopFollowing()
                    }
                }
                // Content growth moves the bottom away from a stationary
                // reader. Follow it only if they were already at the end.
                if scrollableHeight != current.height {
                    scrollableHeight = current.height
                    if followsLatestReply, !isScrollingManually, current.height > 0 {
                        // Keep an explicit last-row target through asynchronous
                        // measurements instead of reverting to an estimate.
                        if let bottomTarget, scrollPosition.viewID(type: UUID.self) == bottomTarget { return }
                        scrollPosition.scrollTo(edge: .bottom)
                    }
                }
            }
            .overlay {
                if hasTimeline {
                    let committedVisible = turns.visibleUserIDs(for: visibleMessages)
                    let visibleTurns = if let preview, visibleMessages.contains(preview.id) {
                        committedVisible.union([preview.originMessageID])
                    } else {
                        committedVisible
                    }
                    ChatTimelineRail(
                        turns: turns, visibleIDs: visibleTurns,
                        bookmarkedIDs: Set(storedBookmarks.split(separator: ",").compactMap { UUID(uuidString: String($0)) }),
                        jump: { id, animate in
                            scrubHeight = nil
                            followsLatestReply = id == lastMessageID
                            // Far jumps land directly. Animating through hundreds of lazily measured rows
                            // can change the scroll estimate while the animation is already in flight.
                            let animation: Animation? = animate && !reduceMotion && visibleMessages.contains(id)
                                ? .easeOut(duration: 0.16) : nil
                            withAnimation(animation) {
                                // Replace the bottom edge in the bound position too.
                                // A proxy-only jump snaps back on the next resize.
                                scrollPosition.scrollTo(id: id, anchor: .top)
                            }
                        },
                        scrub: { fraction in
                            followsLatestReply = false
                            let height = scrubHeight ?? scrollableHeight
                            scrubHeight = height
                            scrollPosition.scrollTo(y: fraction * height)
                        },
                        toggleBookmark: toggleBookmark
                    )
                    .padding(.top, headerHeight)
                    .padding(.bottom, 12)
                }
            }
            .onScrollPhaseChange { _, phase, context in
                switch phase {
                case .tracking, .interacting, .decelerating:
                    isScrollingManually = true
                case .idle:
                    if isScrollingManually { followsLatestReply = Self.isNearEnd(context.geometry) }
                    isScrollingManually = false
                default:
                    break
                }
            }
            .onChange(of: tail) { _, _ in
                guard followsLatestReply, !isScrollingManually else { return }
                if let bottomTarget, !visibleMessages.contains(bottomTarget) {
                    scrollPosition.scrollTo(id: bottomTarget, anchor: .bottom)
                } else {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            }
    }

    private struct Viewport: Equatable {
        let height: CGFloat
        let nearEnd: Bool
        let offset: CGFloat
    }

    private func stopFollowing() {
        followsLatestReply = false
        if scrollPosition.edge == .bottom { scrollPosition = ScrollPosition(idType: UUID.self) }
    }

    private func toggleBookmark(_ id: UUID) {
        var bookmarks = Set(storedBookmarks.split(separator: ",").map(String.init))
        if !bookmarks.insert(id.uuidString).inserted { bookmarks.remove(id.uuidString) }
        storedBookmarks = bookmarks.sorted().joined(separator: ",")
    }

    private static func isNearEnd(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height - geometry.visibleRect.maxY <= 2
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
