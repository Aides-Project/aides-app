import AidesCore
import SwiftUI

struct ChatContextPicker: View {
    let workspace: Workspace
    let chat: Chat
    let model: ModelProfile
    let target: ChatTurnTarget
    var reference: Message?
    var requested: TurnReview?
    let consume: (ComposerMention) -> Void
    var origin: String? = nil
    var sourceIsCurrent: () -> Bool = { true }
    @Environment(\.dismiss) private var dismiss
    @ViewState private var options: ContextOptions?
    @ViewState private var selection = TurnSelection(revision: 0)
    @ViewState private var error: String?
    @ViewState private var fromChat: UUID?
    @ViewState private var preference = ""
    @ViewState private var expanded = Set<UUID>()
    @ViewState private var previews = [UUID: String]()
    @ViewState private var opened: ChatTurnTarget?

    private var live: Bool {
        guard let opened, sourceIsCurrent() else { return false }
        return opened == ChatTurnTarget(workspace, chat: chat, model: model)
    }

    private var canUse: Bool {
        guard live, let options else { return false }
        return target.accepts(selection, in: options) &&
            WorkspaceLookup.available(selection, from: target.area, in: workspace.state)
    }

    private func ordered(_ items: [TurnOption]) -> [TurnOption] {
        guard let requested, let item = items.first(where: { $0.id == requested.id }) else { return items }
        return [item] + items.filter { $0.id != requested.id }
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text(L10n.text("Context for next message")).desktopUIFont(.headline)
            if let origin { Text(verbatim: origin).desktopUIFont(.callout) }
            Text(model.name + " · " + workspace.state.billingLabel(for: model)).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(DesktopWarning()) }
            if !selection.withinLimits {
                Text(L10n.text("Use up to 8 documents and 64 approved sources.")).foregroundStyle(DesktopWarning())
            }
            if let options, live {
                Form {
                    if let sources = selection.workspaceSources {
                        Section {
                            ForEach(sources, id: \.self) { source in
                                WorkspaceLookupReference(workspace: workspace, source: source, chat: chat,
                                                         targetID: selection.handoffChatID) {
                                    selection.removeWorkspaceSource(source)
                                }
                            }
                        } header: {
                            DesktopSectionHeader(L10n.text("Workspace references"))
                        }
                    }
                    if !model.kind.isLocal {
                        Section {
                            Text(L10n.text("Only selected sources may be sent with this message. Expand a source to review it."))
                            Toggle(L10n.text("Allow up to 3 additional lookup requests"), isOn: $selection.lookup)
                                .disabled(selection.canvasSummary != nil)
                            if !preference.isEmpty {
                                Toggle(preference, isOn: Binding(get: { selection.approvePreference == true },
                                                                 set: { selection.approvePreference = $0 }))
                            }
                        } header: {
                            DesktopSectionHeader(L10n.text("Cloud approval"))
                        }
                    }
                    Section {
                        ForEach(ordered(options.items)) { item in
                            optionRow(item)
                        }
                        ForEach(options.unavailableAccounts ?? []) { issue in
                            if issue.workspace == workspace.currentWorkspaceID {
                                AccountAccessNotice(workspace:workspace,issue:issue,inSheet:true)
                            }
                        }
                        if options.items.isEmpty && options.unavailableAccounts?.isEmpty != false && selection.workspaceSources == nil {
                            Text(L10n.text("No additional sources available."))
                        }
                    } header: {
                        DesktopSectionHeader(L10n.text("Skills and references"))
                    }
                    if options.supportsDocumentAnalysis == true && selection.documents.count == 2 {
                        Section {
                            Toggle(L10n.text("Analyze with two agents"), isOn: Binding(
                                get: { selection.analysisDocuments != nil },
                                set: { selection.analysisDocuments = $0 ? selection.documents : nil }
                            ))
                            .toggleStyle(.switch)
                            .disabled(!selection.permitsAnalysis(local: model.kind.isLocal))
                            .accessibilityIdentifier("analyze-with-agents")
                            Text(L10n.text("Choose only two full documents. Each agent sends your question and one document to this model, in turn. The final reply uses both documents and their analyses."))
                                .desktopUIFont(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if !model.kind.isLocal && !selection.lookup {
                                Text(L10n.text("Allow lookup requests above to use two additional model requests."))
                                    .desktopUIFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if model.kind.isLocal && selection.canvasSummary == nil {
                        Section {
                            Picker(L10n.text("Chat"), selection: $fromChat) {
                                Text(L10n.text("None")).tag(UUID?.none)
                                ForEach(workspace.state.chats.filter { $0.archivedAt == nil }) { Text(chatTitle($0)).tag(Optional($0.id)) }
                            }.onChange(of: fromChat) { old, _ in if old != nil { selection.reference = nil } }.desktopSelectionControl()
                            if let source = workspace.state.chats.first(where: { $0.id == fromChat }) {
                                Picker(L10n.text("Message"), selection: $selection.reference) {
                                    Text(L10n.text("None")).tag(UUID?.none)
                                    ForEach(source.messages.filter { $0.role != .system && $0.privateReplyExpiry == nil }) {
                                        Text(String($0.text.prefix(60))).tag(Optional($0.id))
                                    }
                                }.desktopSelectionControl()
                                if let message = source.messages.first(where: { $0.id == selection.reference && $0.privateReplyExpiry == nil }) {
                                    Text(message.text).desktopContentFont().textSelection(.enabled)
                                    Text(L10n.text("The reply will be saved in the current chat. Access is limited to this turn."))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } header: {
                            DesktopSectionHeader(L10n.text("Reference one message"))
                        }
                    }
                }.formStyle(.grouped)
                .onChange(of: selection.acceptsAnalysis(local: model.kind.isLocal)) { _, valid in
                    if !valid { selection.analysisDocuments = nil }
                }
            } else if opened != nil && !live {
                Text(L10n.text("Review sources after a model or permission change.")).foregroundStyle(.secondary)
                Spacer()
            } else { Spacer() }
            HStack {
                Button(L10n.text("Clear")) {
                    guard live else { return }
                    workspace.turnSelections[chat.id] = nil
                    dismiss()
                }.disabled(!live)
                Spacer()
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Use once")) {
                    guard canUse else { return }
                    workspace.turnSelections[chat.id] = selection.hasChoices ? selection : nil
                    if let requested, let mention = requested.mention, selection.approved.contains(requested.id) {
                        consume(mention)
                    }
                    dismiss()
                }
                .disabled(!canUse)
                .buttonStyle(.desktopFlatProminent)
            }
        }
        .padding().managementSheetSize()
        .task {
            do {
                opened = target
                let payload: ContextOptions
                if workspace.isPreview { payload = ContextOptions(revision: 0, items: []) }
                else { payload = try await workspace.authenticated().post(["context","options"], body: OptionsRequest(chat)) }
                guard !Task.isCancelled, live else { return }
                selection = target.initialSelection(payload.revision)
                if let old = workspace.turnSelections[chat.id] {
                    if target.accepts(old, in: payload),
                       WorkspaceLookup.available(old, from: target.area, in: workspace.state) {
                        selection = old
                    } else if old.workspaceSources != nil || old.handoffChatID != nil {
                        error = L10n.text("Clear this workspace reference and search again.")
                        return
                    }
                }
                if let requested, requested.revision != payload.revision {
                    error = L10n.text("Review sources after a model or permission change.")
                    return
                }
                preference = workspace.state.settings.preference
                if let reference { selection.reference = reference.id }
                fromChat = workspace.state.chats.first { source in source.messages.contains { $0.id == selection.reference } }?.id
                options = payload
                if let requested, let item = payload.items.first(where: { $0.id == requested.id }) {
                    togglePreview(item)
                }
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }

    private func optionRow(_ item: TurnOption) -> some View {
        VStack(alignment: .leading) {
            if model.kind.isLocal && (item.kind == .memory || item.kind == .instruction) {
                Text(item.displayTitle)
            } else {
                Toggle(item.displayTitle, isOn: chosen(item))
                    .disabled(selection.canvasSummary.map { $0.documentID != item.id } ?? false)
                    .disabled(!item.canChoose(local: model.kind.isLocal, preview: previews[item.id],
                                              selection: selection))
            }
            if !model.kind.isLocal && selection.approved.contains(item.id) &&
                (item.kind == .reference || item.kind == .skill) {
                Toggle(item.kind == .skill ? L10n.text("Use this skill") : L10n.text("Include in full"),
                    isOn: Binding(get: {
                        selection.skill == item.id || selection.documents.contains(item.id)
                    }, set: { on in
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
            if let source = item.canvasChoice, selection.documents.contains(item.id) {
                ChatCanvasConsent(selection: $selection, source: source, reviewed: previews[item.id] != nil)
            }
            if item.kind == .progress {
                Text(model.kind.isLocal
                     ? L10n.text("Select the component for this turn. Changes require approval.")
                     : L10n.text("Allow lookup to share operation descriptions and results with this model once. Changes require approval."))
                .desktopUIFont(.caption).foregroundStyle(.secondary)
            }
            if !item.eligible && !model.kind.isLocal { Text(L10n.text("Local only")).desktopUIFont(.caption) }
            if !item.preview.isEmpty { Text(item.preview).desktopUIFont(.caption).foregroundStyle(.secondary) }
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
            if expanded.contains(item.id) {
                if let text = previews[item.id] {
                    Text(text).desktopContentFont().textSelection(.enabled)
                } else { ProgressView() }
            }
        }
    }

    private func togglePreview(_ item: TurnOption) {
        if expanded.remove(item.id) != nil { return }
        expanded.insert(item.id)
        guard previews[item.id] == nil else { return }
        Task {
            do {
                let result: ContextEvidence = try await workspace.authenticated().post(
                    ["context", "preview", item.id.uuidString, String(selection.revision)], body: OptionsRequest(chat))
                guard live, !Task.isCancelled, expanded.contains(item.id) else { return }
                previews[item.id] = result.text
                error = nil
            } catch {
                expanded.remove(item.id)
                self.error = L10n.error(error.localizedDescription)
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
            if item.kind == .skill && model.kind.isLocal {
                let old = selection.skill
                selection.approved.removeAll { $0 == old }
                selection.skill = on ? item.id : nil
            }
            if !on && selection.skill == item.id { selection.skill = nil }
            if !on && selection.canvasSummary?.documentID == item.id { selection.canvasSummary = nil }
            selection.approved.removeAll { $0 == item.id }
            selection.documents.removeAll { $0 == item.id }
            if on {
                selection.approved.append(item.id)
                if item.kind == .progress && !model.kind.isLocal { selection.lookup = true }
                if item.kind == .reference && model.kind.isLocal { selection.documents.append(item.id) }
            }
        })
    }
}

struct UsedContext: View {
    let workspace: Workspace
    let messageID: UUID
    @ViewState private var expanded = false
    @ViewState private var hasContext = false
    @ViewState private var trace: ContextTrace?
    @ViewState private var loaded: ChatSourceScope?

    private struct Request: Equatable {
        let message: UUID
        let session: ChatSession?
        let expandedScope: ChatSourceScope?
    }

    var body: some View {
        let scope = ChatSourceScope(workspace, messageID)
        let request = Request(message: messageID, session: scope.session, expandedScope: expanded ? scope : nil)
        let chinese = DesktopLocalization.shared.language.resolved == .simplifiedChinese
        Group {
            if hasContext, scope.session != nil {
                DisclosureGroup(L10n.text("Context used"), isExpanded: $expanded) {
                    if loaded == scope, let trace {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(trace.attachmentLabels ?? [], id: \.self) { Text(verbatim: $0) }
                            ForEach(trace.sources.filter { $0.kind != .progress }) { source in
                                ChatSourceButton(workspace: workspace, messageID: messageID, key: source.id, source: source) {
                                    Text(verbatim: "[" + source.id + "] " + ChatCitation.caption(source, chinese: chinese))
                                }
                            }
                            ForEach(Array(trace.omissions.enumerated()), id: \.offset) { Text(L10n.lookup($0.element)) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.desktopUIFont(.callout).foregroundStyle(.secondary)
            } else { Color.clear.frame(height: 0) }
        }
        .task(id: request) {
            // Collapsed rows retain only the presence bit. In particular a
            // revision change must not refetch the trace for every old reply.
            trace = nil
            loaded = nil
            guard !workspace.isPreview, request.session != nil else { hasContext = false; return }
            let value: ContextTrace? = try? await workspace.authenticated().get(["context","trace",messageID.uuidString])
            guard !Task.isCancelled, request.session == ChatSession(workspace) else { return }
            guard let value else { hasContext = false; expanded = false; return }
            hasContext = !value.sources.isEmpty || !value.omissions.isEmpty || value.calls > 1 ||
                value.attachmentLabels?.isEmpty == false
            if request.expandedScope == ChatSourceScope(workspace, messageID) {
                loaded = scope
                trace = value
            }
        }
        .onDisappear { trace = nil; loaded = nil; expanded = false }
    }
}

extension TurnOption {
    func canChoose(local: Bool, preview: String?, selection: TurnSelection) -> Bool {
        local || (eligible && (preview != nil || selection.approved.contains(id)))
    }

    var displayTitle: String {
        if kind == .instruction { return L10n.text("Standing instructions") }
        if kind == .memory && label == "latest" { return L10n.text("Latest chat goal") }
        return label.isEmpty ? L10n.text("Memory") : label
    }
}
