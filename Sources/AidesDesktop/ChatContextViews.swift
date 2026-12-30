import AidesCore
import SwiftUI

/// A second window may change the staged turn while this review is open.
/// Compare the complete wire value only when committing. No material leaves memory.
struct ChatReviewBaseline: Equatable {
    private let value: Data?

    init(_ initial: TurnSelection?) {
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = .sortedKeys
        value = try? encoder.encode(initial)
    }

    func matches(_ current: TurnSelection?) -> Bool {
        value != nil && value == Self(current).value
    }
}

enum ChatHistoryReview {
    // Browsing a replacement must not clear the existing selection. Only
    // an otherwise empty, lookup-only turn can make this transition.
    static func mayReviewInterval(_ selection: TurnSelection) -> Bool {
        guard !selection.limitedToMessage else { return false }
        var other = selection
        other.lookup = false
        return other.compatibleWithMessageOnly
    }
}

struct ChatContextPicker: View {
    let workspace: Workspace
    let chat: Chat
    let model: ModelProfile
    let target: ChatTurnTarget
    var reference: Message?
    var requested: TurnReview?
    let consume: (ComposerMention) -> Void
    var attached = false
    var origin: String? = nil
    var sourceIsCurrent: () -> Bool = { true }
    var showAgentTools = false
    var previewChecks: (@MainActor (TurnSelection, ContextOptions) -> ChatSharedSubagentReview?)? = nil
    var confirmChecks: (@MainActor (ChatSharedSubagentReview, ChatSharedSubagentReview?) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @ViewState private var options: ContextOptions?
    @ViewState private var selection = TurnSelection(revision: 0)
    @ViewState private var error: String?
    @ViewState private var fromChat: UUID?
    @ViewState private var preference = ""
    @ViewState private var expanded = Set<UUID>()
    @ViewState private var previews = [UUID: String]()
    @ViewState private var opened: ChatTurnTarget?
    @ViewState private var baseline: ChatReviewBaseline?
    @ViewState private var initial: ChatReviewBaseline?
    @ViewState private var exit = ChatSheetExit()
    @ViewState private var choosingInterval = false
    @ViewState private var previewErrors = [UUID: String]()
    @ViewState private var previewTasks = [UUID: Task<Void, Never>]()
    @ViewState private var search = ""
    @ViewState private var reload = 0
    @ViewState private var checkedRevision: Int?
    @ViewState private var canRetry = false
    @ViewState private var reviewInvalidated = false
    @FocusState private var finding: Bool

    private var live: Bool {
        guard let opened, opened == target, sourceIsCurrent(), chat.archivedAt == nil else { return false }
        return opened.sameReview(as: ChatTurnTarget(workspace, chat: chat, model: model))
    }

    private var fullMessage: ChatSharedSubagentReview? {
        guard selection.subagents == true, requested?.mention == nil, origin == nil,
              let options, live, checkedRevision == workspace.state.revision,
              !choosingInterval, confirmChecks != nil else { return nil }
        return previewChecks?(selection, options)
    }

    private var confirmLabel: String {
        return selection.hasChoices ? L10n.text("Use once") : L10n.text("Done")
    }

    private var toolChoiceCompatible: Bool {
        selection.permitsAgentTools &&
            workspace.canUseMessageOnly(in: chat.id, attached: attached) && workspace.draftApprovals[chat.id] == nil
    }

    private func toolOffer(_ options: ContextOptions) -> AgentToolOffer? {
        guard showAgentTools, origin == nil, reference == nil, requested == nil,
              !choosingInterval, chat.role == .task, !workspace.hasRetiredName(in: chat.id) else { return nil }
        return target.verifiedAgentTools(in: workspace, options: options)
    }

    private func browseOffer(_ options: ContextOptions) -> AgentToolOffer? {
        guard showAgentTools, origin == nil, reference == nil, requested == nil,
              !choosingInterval, chat.role == .task, !workspace.hasRetiredName(in: chat.id),
              selection.chatBrowse != nil || !selection.hasChoices else { return nil }
        return target.verifiedChatBrowse(in: workspace, options: options)
    }

    private var canUse: Bool {
        guard live, !choosingInterval, !workspace.isWorking, let options,
              selection.reviewedInterval == nil || !attached,
              checkedRevision == workspace.state.revision else { return false }
        if model.kind == .mlx && selection.lookup && !workspace.acceptsCurrentInput { return false }
        if let grant = selection.chatBrowse {
            guard browseOffer(options) == grant.offer, target.reviewedChats(grant, in: workspace.state) != nil
            else { return false }
        }
        if let grant = selection.agentTools {
            guard toolChoiceCompatible, toolOffer(options) == grant.offer,
                  grant.matchesTerminalOffer(options) else { return false }
        }
        return !workspace.hasRetiredName(in: chat.id) && selection.preferredName == nil &&
            (!selection.limitedToMessage || workspace.canUseMessageOnly(in: chat.id, attached: attached)) &&
            workspace.selectedMaterialIssue(selection, in: chat.id, attached: attached) == nil &&
            ChatTurnSources.availableReference(selection.reference, in: workspace.state) &&
            target.accepts(selection, in: options) &&
            WorkspaceLookup.available(selection, from: target.area, in: workspace.state)
    }

    private func messageOnlySection(_ options: ContextOptions) -> some View {
        let compatible = workspace.canUseMessageOnly(in: chat.id, attached: attached)
        let hint = selection.messageOnly == true
            ? L10n.text("This reply uses only your message text. It skips chat history, memory, preferences, skills and lookups.")
            : L10n.text("When enabled, only your message text is used. This clears other source choices for this turn and skips chat history, memory, preferences, skills and lookups.")
        return Section {
            if options.supportsMessageOnly == true {
                Toggle(L10n.text("This message only"), isOn: Binding(
                    get: { selection.messageOnly == true },
                    set: { on in
                        guard !on || compatible else { return }
                        selection = on ? target.messageOnlySelection(options.revision) : target.initialSelection(options.revision)
                        fromChat = nil
                        search = ""
                    }))
                    .disabled(!compatible && selection.messageOnly != true)
                    .accessibilityIdentifier("chat-message-only")
                Text(compatible ? hint : L10n.text("Remove attachments, device targets and project checks to use just this message."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L10n.text("This host cannot guarantee a reply limited to this message."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .accessibilityIdentifier("chat-message-only-unavailable")
            }
        }
    }

    private func selectedMaterialSection(_ options: ContextOptions) -> some View {
        let checking = workspace.projectSelections[chat.id] != nil
        return Section {
            if options.supportsSelectedOnly == true {
                Toggle(L10n.text("Use only selected material"), isOn: Binding(
                    get: { selection.selectedOnly == true },
                    set: { on in
                        guard !on || workspace.projectSelections[chat.id] == nil else { return }
                        selection.useOnlyMaterial(on)
                        if on { fromChat = nil }
                    }))
                    .disabled(checking && selection.selectedOnly != true)
                    .accessibilityIdentifier("chat-selected-only")
                if let issue = workspace.selectedMaterialIssue(selection, in: chat.id, attached: attached) {
                    Text(verbatim: issue).foregroundStyle(DesktopWarning())
                } else if checking {
                    Text(L10n.text("Clear the project check in the composer to use only selected material."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                } else {
                    Text(selection.selectedOnly == true
                         ? L10n.text("This reply uses only attachments and selected documents. It skips history, saved preferences and additional lookups. A selected skill may guide formatting.")
                         : L10n.text("When enabled, this reply uses only attachments and selected documents. It skips history, saved preferences and additional lookups. A selected skill may guide formatting."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(L10n.text("This host cannot guarantee a reply limited to selected material."))
            }
        }
    }

    private func commit(_ next: TurnSelection?, displayed: ChatSharedSubagentReview? = nil) {
        guard live, !workspace.isWorking else { return }
        guard baseline?.matches(workspace.turnSelections[chat.id]) == true else {
            error = L10n.text("This chat’s sources changed in another window. Close and review them again.")
            options = nil
            baseline = nil
            return
        }
        if next?.preferredName != nil || (workspace.hasRetiredName(in: chat.id) && next != nil) {
            error = NameDraftWarning.reason
            return
        }
        let current = displayed == nil ? nil : fullMessage
        if let next { workspace.turnSelections[chat.id] = next }
        else { workspace.clearSources(in: chat.id) }
        if let requested, let mention = requested.mention, next?.approved.contains(requested.id) == true {
            consume(mention)
        }
        if let displayed { confirmChecks?(displayed, current) }
        dismiss()
    }

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField(L10n.text("Search skills and references"), text: $search)
                .focused($finding).accessibilityIdentifier("chat-context-search")
            DesktopClearSearch(text: $search) { finding = true }
        }
        .desktopInput(.search)
        .background {
            Button("") { finding = true }
                .keyboardShortcut("f").frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    @ViewBuilder private func subagentConsent(_ options: ContextOptions, _ displayed: ChatSharedSubagentReview?) -> some View {
        ChatSubagentConsent(selection: $selection,
                            compatible: workspace.canUseMessageOnly(in: chat.id, attached: attached),
                            local: model.kind.isLocal, supported: target.supportsSubagents(in: options),
                            showingFullMessage: displayed != nil)
        if let displayed {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: displayed.recipient).desktopUIFont(.body, weight: .medium)
                Text(verbatim: ChatSharedSubagentReview.notice)
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Text(verbatim: ccText("Full message", "本条全文")).desktopUIFont(.body, weight: .medium)
                Text(verbatim: displayed.original.trimmed)
                    .desktopContentFont().textSelection(.enabled).lineLimit(nil)
                    .accessibilityIdentifier("chat-context-shared-text")
                if !model.kind.isLocal {
                    Text(verbatim: ChatSharedSubagentReview.cost)
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func localReview(_ options: ContextOptions, _ displayed: ChatSharedSubagentReview?) -> some View {
        Section {
            if workspace.acceptsCurrentInput {
                let available = selection.permitsLookupChoice && selection.analysisDocuments == nil
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(L10n.text("Allow up to 3 additional lookup requests"), isOn: Binding(
                        get: { selection.lookup },
                        set: { enabled in
                            guard !enabled || (workspace.acceptsCurrentInput && available) else { return }
                            selection.setLookup(enabled)
                        }))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chat-context-lookup")
                        .disabled(!selection.lookup && !available)
                    Text(available
                         ? ccText("The local model may look up authorized results from other areas, projects and components you haven’t selected. This doesn’t enable subtasks.",
                                  "本机模型可按需检索工作区内获准的资料，范围可能包括未选中的组件，以及其他领域和项目的结果。开启检索不会自动开启子任务。")
                         : ccText("Use additional lookups separately from document analysis, projections and reply widgets.",
                                  "请将额外检索与逐份文档分析、试算和回复小组件分开使用。"))
                        .desktopUIFont(.callout)
                        .foregroundStyle(selection.lookup ? AnyShapeStyle(DesktopWarning()) : AnyShapeStyle(DesktopSecondary()))
                        .fixedSize(horizontal: false, vertical: true)
                }
                subagentConsent(options, displayed)
            } else {
                Text(verbatim: Workspace.inputPolicyNotice).desktopUIFont(.callout)
                    .foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func cloudReview(_ options: ContextOptions, _ displayed: ChatSharedSubagentReview?) -> some View {
        let required = selection.lookup && selection.requiresCloudLookup(in: options)
        return Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: ccText("Recipient ", "接收方 ") + workspace.state.billingLabel(for: model))
                    .desktopUIFont(.body, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(L10n.text("Allow up to 3 additional lookup requests"), isOn: Binding(
                    get: { selection.lookup },
                    set: { selection.setLookup($0) }))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-context-lookup")
                    .disabled(required || selection.canvasSummary != nil || selection.selectedOnly == true)
                Text(selection.lookup
                     ? L10n.text("Lookups may send this cloud model permitted results beyond your selection, including other areas and projects. Local-only content is excluded.")
                     : ccText("If enabled, lookups can send this cloud model approved results beyond your selection, including other areas and projects. Local-only content is excluded.",
                              "开启后，检索可向此云端模型发送所选范围以外的获准结果，包括其他领域和项目的资料。仅限本地的内容不会发往云端。"))
                    .desktopUIFont(.callout)
                    .foregroundStyle(selection.lookup ? AnyShapeStyle(DesktopWarning()) : AnyShapeStyle(DesktopSecondary()))
                    .fixedSize(horizontal: false, vertical: true)
                if required {
                    Text(ccText("Deselect components and document analysis before turning lookups off.",
                                "如需关闭额外检索，请先取消所选组件和文档分析。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                if selection.selectedOnly != true && selection.canvasSummary == nil {
                    Text(L10n.text("An ordinary reply may use up to 6 recent eligible exchanges with this model in this chat."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
                if workspace.state.settings.reviewModelID != nil {
                    Text(L10n.text("Your local review model checks the proposed text before it goes to the cloud and can block sending."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if selection.selectedOnly != true { subagentConsent(options, displayed) }
            if !preference.isEmpty && selection.selectedOnly != true {
                VStack(alignment: .leading, spacing: 6) {
                    let safe = ModelContent.classify(preference) != .credential
                    Toggle(L10n.text("Global reply preference"), isOn: Binding(
                        get: { selection.approvePreference == true }, set: {
                            selection.clearSubagentConsent()
                            selection.approvePreference = $0
                        }))
                        .disabled(!safe && selection.approvePreference != true)
                    Text(verbatim: safe ? preference : ccText("Remove credentials in Reply preferences first.",
                                                               "请先在回复偏好中移除凭据。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Cloud approval"))
        }
    }

    private func catalog(_ options: ContextOptions) -> some View {
        let limited = selection.selectedOnly == true
        let items = limited ? options.items.filter { $0.kind == .reference || $0.kind == .skill } : options.items
        let visible = ChatReviewOptions.visible(items, search: search, requested: requested?.id, approved: selection.approved)
        return Section {
            if items.contains(where: { $0.kind == .memory && (model.kind.isLocal || $0.eligible) }) {
                Text(model.kind.isLocal ? ReplyMemoryNotice.local : ReplyMemoryNotice.cloud)
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-saved-memory-scope")
            }
            if items.contains(where: { $0.kind == .instruction }) {
                Text(ccText("Standing instructions don’t require lookups. For the same issue, your message comes first, then project instructions, then area instructions.",
                            "常驻指令无需额外检索。同一事项以本条消息为先，其次是项目指令，再是领域指令。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !search.trimmed.isEmpty && !visible.contains(where: { $0.displayTitle.localizedStandardContains(search.trimmed) }) {
                Text(visible.isEmpty ? L10n.text("No matching sources.") :
                    ccText("No matches. Selected sources remain visible.", "没有匹配项，仍显示已选来源。"))
            }
            ForEach(visible) { item in optionRow(item) }
            ForEach(options.unavailableAccounts ?? []) { issue in
                if issue.workspace == workspace.currentWorkspaceID {
                    AccountAccessNotice(workspace:workspace,issue:issue,inSheet:true)
                }
            }
            if items.isEmpty && options.unavailableAccounts?.isEmpty != false && selection.workspaceSources == nil &&
                (limited || !model.kind.isLocal || options.replyWidgets.isEmpty) {
                Text(L10n.text("No additional sources available."))
            }
        } header: {
            DesktopSectionHeader(L10n.text("Skills and references"))
        }
    }

    var body: some View {
        let names = ChatReferenceNames(workspace.state)
        let displayed = fullMessage
        VStack(alignment: .leading, spacing: 10) {
            DesktopSectionHeader(L10n.text("Context for next message"))
            if let options, live, checkedRevision == workspace.state.revision {
                if !selection.stagesHostTools && !options.items.isEmpty && !selection.limitedToMessage &&
                    !choosingInterval && selection.reviewedInterval == nil { searchBar }
                Form {
                    Section {
                        if let origin { Text(verbatim: origin).desktopUIFont(.body, weight: .semibold) }
                        SettingsDetail(L10n.text("Chat"), value: names.title(chat))
                        SettingsDetail(L10n.text("Model"), value: model.localPickerName)
                        if model.kind.isLocal {
                            SettingsDetail(L10n.text("Workspace host"), value: ModelHost.label(workspace))
                        } else {
                            SettingsDetail(ccText("Cloud provider", "云端服务商"), value: workspace.state.billingLabel(for: model))
                        }
                        if !selection.withinLimits {
                            Text(L10n.text("Use up to 8 documents and 64 approved sources.")).foregroundStyle(DesktopWarning())
                        }
                        if selection.hasReportChoices {
                            Text(verbatim: ccText(
                                "Use up to two documents. To use another kind of source, turn off the projection and remove any reply widget.",
                                "最多可选两份文档。如需使用其他类型的来源，请关闭试算并取消所选小组件。"))
                                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let offer = browseOffer(options) {
                        ChatBrowseSection(workspace: workspace, target: target, offer: offer,
                            compatible: workspace.canUseMessageOnly(in: chat.id, attached: attached) &&
                                workspace.draftApprovals[chat.id] == nil, selection: $selection)
                    }
                    if selection.chatBrowse == nil, let offer = toolOffer(options) {
                        ChatAgentToolSection(offer: offer, terminalVersion: options.agentTerminalVersion,
                                             host: workspace.deviceName,
                                             compatible: toolChoiceCompatible, selection: $selection)
                    }
                    if !selection.stagesHostTools && (selection.reviewedInterval != nil || choosingInterval ||
                       (model.kind == .chatGPT && options.supportsReviewedInterval == true &&
                        !attached && origin == nil && reference == nil && !workspace.nameDrafts.contains(chat.id) &&
                        ChatHistoryReview.mayReviewInterval(selection) &&
                        chat.messages.count >= 2 * (options.supportsShortInterval == true ? 1 : ReviewedInterval.legacyMinimum))) {
                        ConversationRangePicker(workspace: workspace, chat: chat, target: target,
                            revision: options.revision, recipient: workspace.state.billingLabel(for: model),
                            allowsShort: options.supportsShortInterval == true,
                            allowsStart: options.supportsConfirmedStart == true, selection: $selection, choosing: $choosingInterval)
                    }
                    if !selection.stagesHostTools && !choosingInterval && selection.reviewedInterval == nil &&
                        origin == nil && selection.preferredName == nil && !workspace.nameDrafts.contains(chat.id) {
                        messageOnlySection(options)
                    }
                    if !selection.stagesHostTools && !choosingInterval && selection.reviewedInterval == nil &&
                        !selection.limitedToMessage && !workspace.nameDrafts.contains(chat.id) {
                        if selection.selectedOnly == true || selection.hasSelectedMaterial(attachments:attached) {
                            selectedMaterialSection(options)
                        }
                        if let sources = selection.workspaceSources {
                            let ordered = WorkspaceMessageOrder.resolve(sources, in: workspace.state)
                            Section {
                                if model.kind == .chatGPT && sources.contains(where: { $0.kind == .message }) {
                                    Text(ccText("These references are added to the message. Recent turns may also be sent. Some may be omitted to fit. To send just a range, remove the references and choose a range instead.",
                                                "引用会随新消息发送，仍可能带上近期对话。内容过长时会省略部分近期对话。要只发一段原文，请移除引用后选择连续问答。"))
                                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if let ordered {
                                    let canReview = model.kind == .chatGPT && options.supportsReviewedInterval == true &&
                                        ordered.first?.chat == chat.id && !attached && origin == nil && reference == nil
                                    Text(canReview
                                         ? ccText("References keep their original order within a chat. Numbers apply only to this list. For a specific turn, check the original chat or select a range.",
                                                  "同一对话的引用按原顺序排列。编号只表示列表顺序。问到「第几轮」时，请核对原文，必要时改用选段。")
                                         : ccText("References keep their original order within a chat. Numbers apply only to this list. Check the original chat for a specific turn.",
                                                  "同一对话的引用按原顺序排列。编号只表示列表顺序。问到「第几轮」时，请核对原文。"))
                                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                ForEach(ordered ?? sources, id: \.self) { source in
                                    WorkspaceLookupReference(workspace: workspace, source: source, chat: chat,
                                                             chronological: ordered) {
                                        selection.removeWorkspaceSource(source)
                                    }
                                }
                            } header: {
                                DesktopSectionHeader(L10n.text("Workspace references"))
                            }
                        }
                        if !model.kind.isLocal {
                            cloudReview(options, displayed)
                        } else if model.kind == .mlx && selection.selectedOnly != true {
                            localReview(options, displayed)
                        }
                        catalog(options)
                        if selection.selectedOnly != true && model.kind.isLocal && !options.replyWidgets.isEmpty {
                            Section {
                                ChatReplyWidgetPicker(selection: $selection, options: options)
                            }
                        }
                        if selection.selectedOnly != true && options.supportsAnalysis(count: selection.documents.count) {
                            Section {
                                VStack(alignment: .leading, spacing: 6) {
                                    Toggle(ChatAgentProgress.choice(selection.documents.count), isOn: Binding(
                                        get: { selection.analysisDocuments != nil },
                                        set: { selection.analysisDocuments = $0 ? selection.documents : nil }
                                    ))
                                    .toggleStyle(.switch)
                                    .disabled(!selection.permitsAnalysis(local: model.kind.isLocal) ||
                                              (model.kind == .mlx && selection.lookup && selection.analysisDocuments == nil))
                                    .accessibilityIdentifier("analyze-with-agents")
                                    Text(ccText(
                                        "Select only full documents. Each agent sends your question and one document to this model, in turn. The final reply uses the documents and available analyses.",
                                        "请只选择完整文档。每位助手会依次将你的问题和一份文档发送给此模型，最终回复会使用文档和已完成的分析。"))
                                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                        .fixedSize(horizontal: false, vertical: true)
                                    if model.kind == .mlx && selection.lookup {
                                        Text(ccText("Turn off additional lookups before analyzing documents separately.",
                                                    "请先关闭额外检索，再逐份分析文档。"))
                                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                    } else if !model.kind.isLocal && !selection.lookup {
                                        Text(ccText("Allow lookup requests above for one extra request per document.",
                                                    "请在上方允许查询请求，每份文档会额外请求一次模型。"))
                                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                    }
                                }
                            }
                        }
                        if selection.selectedOnly != true && model.kind.isLocal && selection.canvasSummary == nil && !selection.hasReportChoices {
                            Section {
                                let none = DesktopOption<UUID?>(nil, L10n.text("None"))
                                let chats = workspace.state.chats.filter { $0.archivedAt == nil }
                                DesktopPicker(L10n.text("Chat"), selection: $fromChat, options: [none] + chats.map {
                                    DesktopOption(Optional($0.id), names.title($0))
                                })
                                .onChange(of: fromChat) { old, _ in if old != nil { selection.reference = nil } }
                                if let source = workspace.state.chats.first(where: { $0.id == fromChat && $0.archivedAt == nil }) {
                                    let messages = source.messages.filter { ChatTurnSources.mayReference($0) }
                                    VStack(alignment: .leading, spacing: 6) {
                                        DesktopPicker(L10n.text("Message"), selection: $selection.reference, options: [none] + messages.map {
                                            DesktopOption(Optional($0.id), String($0.text.prefix(60)))
                                        })
                                        if let message = messages.first(where: { $0.id == selection.reference }) {
                                            Text(message.text).desktopContentFont().textSelection(.enabled)
                                            Text(L10n.text("The reply will be saved in the current chat. Access is limited to this turn."))
                                                .foregroundStyle(DesktopSecondary())
                                        }
                                    }
                                }
                            } header: {
                                DesktopSectionHeader(L10n.text("Reference one message"))
                            }
                        }
                    }
                }.formStyle(.desktopSettings)
                .toggleStyle(.switch)
                .onChange(of: selection.reference) { _, reference in
                    if reference != nil { selection.clearSubagentConsent() }
                }
                .onChange(of: selection.acceptsAnalysis(local: model.kind.isLocal)) { _, valid in
                    if !valid { selection.analysisDocuments = nil }
                }
            } else if opened != nil && !live {
                Text(L10n.text("Review sources after a model or permission change.")).foregroundStyle(DesktopSecondary())
                Spacer()
            } else if reviewInvalidated {
                Text(ccText("Your source selection is out of date. A source or its permissions may have changed. Choose again to discard these unconfirmed choices. Your message draft stays.",
                            "本次选择已失效，来源或访问权限可能已更改。重新选择会清除尚未确认的选项，保留消息草稿。"))
                    .fixedSize(horizontal: false, vertical: true)
                Button(ccText("Choose sources again", "重新选择来源")) {
                    guard live else { return }
                    reviewInvalidated = false
                    options = nil
                    initial = nil
                    fromChat = nil
                    search = ""
                    choosingInterval = false
                    reload += 1
                }.buttonStyle(.desktopFlat).accessibilityIdentifier("chat-sources-reselect")
                Spacer()
            } else if let error {
                ScrollView {
                    Text(verbatim: error).foregroundStyle(DesktopWarning())
                    if canRetry {
                        Button(L10n.text("Retry")) { reload += 1 }.buttonStyle(.desktopFlat)
                    }
                }
            } else {
                ProgressView(L10n.text("Checking selected sources")).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            if displayed != nil {
                Text(ccText("Returns to your draft without sending.", "确认后返回草稿，不会发送。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-context-shared-draft")
            }
            SettingsActions(alignment: .trailing) {
                if workspace.turnSelections[chat.id] != nil || workspace.nameDrafts.contains(chat.id) {
                    Button(workspace.nameDrafts.contains(chat.id) ? ccText("Remove from message", "从本条消息移除")
                           : L10n.text("Clear")) { commit(nil) }
                        .disabled(!live || workspace.isWorking || baseline == nil)
                }
                Button(L10n.text("Cancel")) { exit.request(dismiss) }.keyboardShortcut(.cancelAction)
                Button(displayed == nil ? confirmLabel : ChatSharedSubagentReview.allowLabel) {
                    guard canUse else { return }
                    if selection.hasChoices { commit(selection, displayed: displayed) }
                    else if workspace.turnSelections[chat.id] == nil && !workspace.nameDrafts.contains(chat.id) { dismiss() }
                    else { commit(nil) }
                }
                .disabled(!canUse)
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("chat-context-use-once")
            }
            .buttonStyle(.desktopFlat)
        }
        .desktopUIFont(.body)
        .padding(16).managementSheetSize()
        .privacySensitive()
        .chatSheetExit($exit, dirty: live && options != nil && initial?.matches(selection) == false)
        .onDisappear {
            opened = nil
            for task in previewTasks.values { task.cancel() }
            previewTasks.removeAll()
            previews.removeAll()
        }
        .task(id: [reload, workspace.state.revision]) {
            guard !reviewInvalidated else { return }
            error = nil
            canRetry = false
            do {
                let revision = workspace.state.revision
                opened = target
                guard live else { return }
                guard !workspace.hasChange(in: chat.id) else { error = WorkspaceLookup.unavailableRequest; return }
                let previous = workspace.turnSelections[chat.id]
                if options == nil { baseline = ChatReviewBaseline(previous) }
                let payload: ContextOptions
                if workspace.isPreview && target.session.lease == nil { payload = ContextOptions(revision: 0, items: []) }
                else {
                    payload = try await workspace.authenticated().post(
                        ["context","options"], body: OptionsRequest(chat, locale: ccText("en", "zh-Hans")))
                }
                guard !Task.isCancelled, live, revision == workspace.state.revision else { return }
                if let options {
                    // Unrelated sync events can advance the app cursor without
                    // changing the source revision. Never rebase an old grant.
                    let shown = expanded.union(previews.keys).union(selection.approved)
                    guard baseline?.matches(workspace.turnSelections[chat.id]) == true,
                          ChatReviewOptions.unchanged(shown, from: options, to: payload),
                          target.accepts(selection, in: payload),
                          ChatTurnSources.availableReference(selection.reference, in: workspace.state),
                          WorkspaceLookup.available(selection, from: target.area, in: workspace.state) else {
                        previewTasks.values.forEach { $0.cancel() }
                        previews.removeAll()
                        previewErrors.removeAll()
                        expanded.removeAll()
                        baseline = nil
                        checkedRevision = nil
                        reviewInvalidated = true
                        return
                    }
                    self.options = payload
                    checkedRevision = revision
                    return
                }
                selection = target.initialSelection(payload.revision)
                if let old = previous {
                    if let grant = old.chatBrowse, browseOffer(payload) != grant.offer {
                        error = ChatAgentToolReview.changed
                        return
                    }
                    if let grant = old.agentTools,
                       toolOffer(payload) != grant.offer || !grant.matchesTerminalOffer(payload) {
                        error = ChatAgentToolReview.changed
                        return
                    }
                    if old.subagents == true, !target.supportsSubagents(in: payload) {
                        error = ChatSubagentConsent.unavailable
                        return
                    }
                    if old.messageOnly == true, payload.supportsMessageOnly != true {
                        error = L10n.text("This host cannot guarantee a reply limited to this message.")
                        return
                    }
                    if target.accepts(old, in: payload),
                       ChatTurnSources.availableReference(old.reference, in: workspace.state),
                       WorkspaceLookup.available(old, from: target.area, in: workspace.state) {
                        selection = old
                    } else {
                        error = old.workspaceSources != nil
                            ? L10n.text("Clear this workspace reference and search again.")
                            : L10n.text("Clear the previous selection before choosing sources again.")
                        return
                    }
                }
                if let requested, requested.revision != payload.revision {
                    error = L10n.text("Review sources after a model or permission change.")
                    return
                }
                preference = workspace.state.settings.preference
                if let reference {
                    guard selection.messageOnly != true else {
                        error = L10n.text("Only this message cannot be combined with other sources or actions.")
                        return
                    }
                    guard model.kind.isLocal, !selection.hasReportChoices,
                          ChatTurnSources.availableReference(reference.id, in: workspace.state) else {
                        error = L10n.text("Review sources after a model or permission change.")
                        return
                    }
                    selection.clearSubagentConsent()
                    selection.reference = reference.id
                }
                fromChat = workspace.state.chats.first { source in source.messages.contains { $0.id == selection.reference } }?.id
                initial = ChatReviewBaseline(selection)
                options = payload
                checkedRevision = revision
                if let requested, let item = payload.items.first(where: { $0.id == requested.id }) {
                    togglePreview(item)
                }
            } catch {
                guard live, !Task.isCancelled else { return }
                self.error = L10n.error(error.localizedDescription)
                canRetry = true
            }
        }
    }

    private func optionRow(_ item: TurnOption) -> some View {
        VStack(alignment: .leading) {
            if model.kind.isLocal && (item.kind == .memory || item.kind == .instruction) {
                Text(item.displayTitle)
            } else {
                Toggle(item.displayTitle, isOn: chosen(item))
                    .accessibilityIdentifier("select-" + item.id.uuidString)
                    .disabled(selection.canvasSummary.map { $0.documentID != item.id } ?? false)
                    .disabled(!item.canChoose(local: model.kind.isLocal, preview: previews[item.id],
                                              selection: selection))
            }
            if let owner = item.displayScope {
                let version = item.version.map { ccText(" · Version \($0)", " · 第 \($0) 版") } ?? ""
                Text(verbatim: item.kind == .memory
                     ? ReplyMemoryNotice.source(owner, version: item.version, in: workspace.state)
                     : owner.scopeTitle(in: workspace.state) + version)
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.kind.isLocal && selection.approved.contains(item.id) &&
                (item.kind == .reference || item.kind == .skill) {
                Toggle(item.kind == .skill ? L10n.text("Use this skill") : L10n.text("Include in full"),
                    isOn: Binding(get: {
                        selection.skill == item.id || selection.documents.contains(item.id)
                    }, set: { on in
                        selection.clearSubagentConsent()
                        if item.kind == .skill { selection.skill = on ? item.id : nil }
                        else {
                            selection.documents.removeAll { $0 == item.id }
                            if on { selection.documents.append(item.id) }
                            else if selection.canvasSummary?.documentID == item.id {
                                selection.canvasSummary = nil
                            }
                        }
                    }))
            }
            if selection.selectedOnly != true, let source = item.canvasChoice, selection.documents.contains(item.id) {
                if model.kind.isLocal, let options, options.supportsReportCanvas == true,
                   selection.canvasSummary == nil,
                   selection.reportCanvas == nil || selection.reportCanvas?.documentID == item.id {
                    ChatReportCanvasConsent(selection: $selection, source: source, options: options,
                                            reviewed: previews[item.id] != nil)
                }
                if !selection.hasReportChoices && selection.documents.count == 1 {
                    ChatCanvasConsent(selection: $selection, source: source, reviewed: previews[item.id] != nil)
                }
            }
            if item.kind == .progress && selection.selectedOnly != true {
                Text(model.kind.isLocal
                     ? L10n.text("Select the component for this turn. Changes require approval.")
                     : L10n.text("Allow lookup to share operation descriptions and results with this model once. Changes require approval."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            if !item.eligible && !model.kind.isLocal { Text(L10n.text("Local only")).desktopUIFont(.caption) }
            if !item.preview.isEmpty && ModelContent.classify(item.preview) != .credential {
                Text(verbatim: item.preview).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            Button {
                togglePreview(item)
            } label: {
                Label(expanded.contains(item.id) ? L10n.text("Hide content") : L10n.text("Review content"),
                      systemImage: expanded.contains(item.id) ? "chevron.down" : "chevron.right")
                    .desktopUIFont(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("preview-" + item.id.uuidString)
            if let failure = previewErrors[item.id] {
                Text(verbatim: failure).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            if expanded.contains(item.id) {
                if let text = previews[item.id] {
                    Text(text).desktopContentFont().textSelection(.enabled)
                } else { ProgressView() }
            }
        }
    }

    private func togglePreview(_ item: TurnOption) {
        guard live else { return }
        if expanded.remove(item.id) != nil {
            previewTasks.removeValue(forKey: item.id)?.cancel()
            return
        }
        expanded.insert(item.id)
        guard previews[item.id] == nil else { return }
        previewErrors[item.id] = nil
        previewTasks[item.id] = Task {
            defer { if !Task.isCancelled { previewTasks[item.id] = nil } }
            do {
                let result: ContextEvidence = try await workspace.authenticated().post(
                    ["context", "preview", item.id.uuidString, String(selection.revision)], body: OptionsRequest(chat))
                guard live, !Task.isCancelled, expanded.contains(item.id) else { return }
                if ModelContent.classify(result.text) == .credential {
                    expanded.remove(item.id)
                    previewErrors[item.id] = ccText("Cannot preview content containing credentials.", "含有凭据，无法预览。")
                } else {
                    previews[item.id] = result.text
                }
            } catch {
                guard live, !Task.isCancelled else { return }
                expanded.remove(item.id)
                previewErrors[item.id] = L10n.error(error.localizedDescription)
            }
        }
    }

    private func chosen(_ item: TurnOption) -> Binding<Bool> {
        Binding(get: {
            if !model.kind.isLocal { return selection.approved.contains(item.id) }
            switch item.kind {
            case .skill: return selection.skill == item.id
            case .reference: return selection.documents.contains(item.id)
            default: return selection.approved.contains(item.id)
            }
        }, set: { on in
            if !on {
                selection.remove(item.id)
                return
            }
            guard selection.messageOnly != true else { return }
            selection.clearSubagentConsent()
            if selection.selectedOnly == true && item.kind != .reference && item.kind != .skill { return }
            if item.kind == .skill && model.kind.isLocal {
                let old = selection.skill
                selection.approved.removeAll { $0 == old }
                selection.skill = item.id
            }
            selection.approved.removeAll { $0 == item.id }
            selection.documents.removeAll { $0 == item.id }
            selection.approved.append(item.id)
            if item.kind == .reference && model.kind.isLocal { selection.documents.append(item.id) }
        })
    }
}

/// A short ID appears only when the visible project and Area still collide.
struct ChatReferenceNames {
    private let titles: [UUID: String]

    init(_ state: AppState) {
        let chats = state.chats.filter { $0.archivedAt == nil }
        let byName = Dictionary(grouping: chats, by: chatTitle)
        var result = [UUID: String]()
        for (name, group) in byName where group.count > 1 {
            let scopes = Dictionary(grouping: group) { chat in
                let project = state.projects.first { $0.id == chat.projectID }
                let areaID = project?.areaID ?? chat.areaID
                let area = state.areas.first { $0.id == areaID }?.name
                let root = area ?? (areaID == nil && chat.projectID == nil ? L10n.text("Home") : nil)
                return [root, project?.name].compactMap { $0 }.joined(separator: " / ")
            }
            for (scope, duplicates) in scopes {
                for chat in duplicates {
                    let context = scope.isEmpty ? name : "\(name) (\(scope))"
                    result[chat.id] = duplicates.count > 1 || scope.isEmpty ?
                        context + " #" + chat.id.uuidString.prefix(8) : context
                }
            }
        }
        titles = result
    }

    func title(_ chat: Chat) -> String {
        if chat.title.trimmed.isEmpty { return L10n.text("New Chat") }
        let title = titles[chat.id] ?? chatTitle(chat)
        return ModelContent.classify(title) == .credential ? L10n.text("Chat") : title
    }
}

enum ChatReviewOptions {
    /// A suspended account or an expired permission can change the visible
    /// subset without updating the catalog revision. Ordering is incidental.
    static func unchanged(_ shown: Set<UUID>, from before: ContextOptions, to after: ContextOptions) -> Bool {
        guard before.revision == after.revision else { return false }
        let original = Dictionary(grouping: before.items.filter { shown.contains($0.id) }, by: \.id)
        return original.count == shown.count && original.values.allSatisfy { $0.count == 1 } &&
            original == Dictionary(grouping: after.items.filter { shown.contains($0.id) }, by: \.id)
    }

    /// Keep every approved item visible during filtering so the review cannot
    /// conceal a previously authorized source. Filtering never changes the grant.
    static func visible(_ items: [TurnOption], search: String, requested: UUID?, approved: [UUID]) -> [TurnOption] {
        let query = search.trimmed
        let selected = Set(approved)
        let matches = query.isEmpty ? items : items.filter {
            selected.contains($0.id) || $0.displayTitle.localizedStandardContains(query)
        }
        guard let requested, let item = matches.first(where: { $0.id == requested }) else { return matches }
        return [item] + matches.filter { $0.id != requested }
    }
}

struct UsedContext: View {
    let workspace: Workspace
    let message: Message
    let sources: ChatSources
    @ViewState private var expanded = false
    @ViewState private var hasContext = false
    @ViewState private var sourceCount = 0
    @ViewState private var trace: ContextTrace?
    @ViewState private var failed = false
    @ViewState private var retryID = 0
    @ViewState private var editing: ContextCitation?
    private struct AboutSource: Identifiable {
        let id = UUID()
        let revision: Int
    }
    @ViewState private var aboutSource: AboutSource?
    @ViewState private var hasNameSource = false

    private struct Request: Equatable {
        let message: UUID
        let session: ChatSession?
        let active: ChatSourceScope?
        let revision: Int?
        let retryID: Int
    }

    var body: some View {
        let scope = ChatSourceScope(workspace, message.id)
        let blocks = message.presentation?.blocks ?? []
        let inline = blocks.contains(where: \.hasSourcePin)
        let request = Request(message: message.id, session: scope.session, active: expanded || inline ? scope : nil,
                              revision: message.presentation?.revision, retryID: retryID)
        let index = sources.scope == scope ? sources.index : nil
        VStack(alignment: .leading, spacing: 0) {
            if failed, scope.session != nil {
                Button(ccText("Retry loading sources", "重新读取来源")) { retryID += 1 }
                    .desktopLink().desktopUIFont(.callout)
            } else if hasContext, scope.session != nil {
                // The disclosure includes instructions and memories, even
                // though only references receive an inline citation number.
                let count = index?.entries.count ?? sourceCount
                let title = count > 0 ? ccText(count == 1 ? "1 source" : "\(count) sources", "\(count) 个来源")
                    : L10n.text("Context used")
                if hasNameSource {
                    Text(ccText("This local draft stays in the chat and won’t be used for follow-ups.",
                                "这段本地草稿保留在对话中，不会自动带入后续消息。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).padding(.top, 8)
                }
                DisclosureGroup(title, isExpanded: $expanded) {
                    if let trace, let index {
                        VStack(alignment: .leading, spacing: 8) {
                            if let revision = trace.preferredNameRevision {
                                Button(ccText("View current name setting", "查看称呼的当前状态")) {
                                    aboutSource = AboutSource(revision: revision)
                                }
                                    .desktopLink().accessibilityIdentifier("about-name-source")
                                Text(ccText("Provided to the host’s local model for this reply only.",
                                            "仅在这次回复中提供给主机的本地模型。"))
                            }
                            if trace.calls > 0 && !index.entries.isEmpty {
                                Text(ccText("These sources were provided to the model. The list cannot tell which ones shaped the reply.",
                                            "以下来源已提供给模型。清单无法说明模型实际采纳了哪些内容。"))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            ForEach(Array(trace.omissions.enumerated()), id: \.offset) { Text(L10n.lookup($0.element)) }
                            ForEach(index.entries) { entry in
                                ChatSourceButton(workspace: workspace, messageID: message.id, entry: entry) {
                                    Text(verbatim: entry.title)
                                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                }
                                .accessibilityIdentifier("chat-source-list-item")
                                if let owner = entry.displayScope {
                                    Text(verbatim: owner.scopeTitle(in: workspace.state))
                                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                } else if let source = entry.source.location.workspaceSource {
                                    WorkspaceSourceCaption(details: .init(source, in: workspace.state), readOnly: true)
                                }
                                if entry.source.kind == .memory || entry.source.kind == .instruction {
                                    Button(ccText("Review or correct", "查看或更正")) {
                                        guard scope == ChatSourceScope(workspace, message.id),
                                              sources.contains(entry, in: scope) else { return }
                                        editing = entry.source
                                    }.desktopLink().accessibilityIdentifier("chat-source-edit-memory")
                                    .accessibilityLabel(ccText("Review or correct ", "查看或更正") + entry.title)
                                }
                            }
                            if trace.calls > 1 {
                                Text(verbatim: ccText("\(trace.calls) model requests", "调用模型 \(trace.calls) 次"))
                            }
                            ForEach(Array((trace.attachmentLabels ?? []).enumerated()), id: \.offset) { Text(verbatim: $0.element) }
                        }.padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .accessibilityIdentifier("chat-source-list")
                .padding(.top, 10)
            }
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            trace = nil
            sources.clear()
            let generation = sources.generation
            failed = false
            guard request.session != nil, !workspace.isPreview || (inline && request.session?.lease != nil) else {
                hasContext = false
                return
            }
            let value: ChatCitationTrace
            do {
                value = try await workspace.authenticated().get(
                    ["context", "trace", message.id.uuidString], query: [URLQueryItem(name: "display", value: "citation")])
            } catch {
                guard !Task.isCancelled, generation == sources.generation,
                      request.session == ChatSession(workspace) else { return }
                if case ServerError.response(let status, _) = error, [401, 403, 404].contains(status),
                   request.active == ChatSourceScope(workspace, message.id) {
                    workspace.sourceRevocations.record(scope, keys: Set(blocks.compactMap(\.sourcePinKey)))
                }
                hasContext = false
                failed = true
                return
            }
            guard !Task.isCancelled, generation == sources.generation, request.session == ChatSession(workspace) else { return }
            let index: ChatCitationIndex
            if let active = request.active {
                guard active == ChatSourceScope(workspace, message.id) else { return }
                sources.install(value, blocks: blocks, in: workspace, scope: active, generation: generation)
                guard let live = sources.index else { return }
                index = live
                trace = value.trace
            } else {
                // Ordinary collapsed rows keep only presence and count.
                index = ChatCitationIndex(value, blocks: blocks)
            }
            let other = value.trace.preferredNameRevision != nil || !value.trace.omissions.isEmpty || value.trace.calls > 1 ||
                value.trace.attachmentLabels?.isEmpty == false
            sourceCount = index.entries.count
            hasNameSource = value.trace.preferredNameRevision != nil
            hasContext = !index.entries.isEmpty || other
        }
        .sheet(item: $editing) { source in
            MemorySettingsView(workspace: workspace, reveal: source)
                .managementSheetSize().privacySensitive()
        }
        .sheet(item: $aboutSource) { source in
            AboutMeSourceSheet(workspace: workspace, revision: source.revision)
        }
        .onChange(of: scope.session) { editing = nil; hasNameSource = false }
        .onChange(of: workspace.workspaceResetRevision) { aboutSource = nil }
        .onChange(of: message.id) { editing = nil; aboutSource = nil; hasNameSource = false }
        .onDisappear { trace = nil; sources.clear(); expanded = false; editing = nil }
    }
}

extension TurnOption {
    func canChoose(local: Bool, preview: String?, selection: TurnSelection) -> Bool {
        if selection.messageOnly == true { return false }
        if !local && kind == .progress && !selection.lookup { return selection.approved.contains(id) }
        if selection.selectedOnly == true && kind != .reference && kind != .skill { return false }
        if selection.hasReportChoices && !selection.approved.contains(id) {
            return local && kind == .reference && selection.documents.count < 2 && selection.analysisConnector != id
        }
        return local || (eligible && (preview != nil || selection.approved.contains(id)))
    }

    var displayTitle: String {
        if kind == .instruction { return L10n.text("Standing instructions") }
        if kind == .memory && label == "latest" { return L10n.text("Latest chat goal") }
        if ModelContent.classify(label) == .credential { return L10n.text("Source") }
        return label.isEmpty ? L10n.text("Memory") : label
    }
}
