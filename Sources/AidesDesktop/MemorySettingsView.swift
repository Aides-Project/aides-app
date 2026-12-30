import AidesCore
import SwiftUI

struct MemorySettingsView: View {
    let workspace: Workspace
    var initial: ContextScope = .global
    var message: Message?
    var excerpt: String?
    var reveal: ContextCitation?
    var fixedScope = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let session = ChatSession(workspace) {
                MemorySettingsPage(workspace: workspace, initial: initial, message: message, excerpt: excerpt,
                                   session: session, reveal: reveal, fixedScope: fixedScope)
                    .id(workspace.workspaceResetRevision)
                    .id(workspace.deviceID)
                    .id(initial)
                    .id(message?.id)
                    .id(reveal?.location)
            } else {
                let unavailable = ContentUnavailableView(L10n.text("Not connected"), systemImage: "wifi.slash")
                if message != nil || reveal != nil {
                    VStack {
                        unavailable
                        Button(L10n.text("Cancel")) { dismiss() }
                            .buttonStyle(.desktopFlat)
                            .keyboardShortcut(.cancelAction)
                    }
                    .modalBackdropDismiss()
                } else {
                    unavailable
                }
            }
        }
    }
}

struct MemorySettingsSearch: View {
    @Binding var search: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
            TextField(L10n.text("Search memory"), text: $search)
                .focused($focused)
                .accessibilityIdentifier("memory-search")
            DesktopClearSearch(text: $search) { focused = true }
        }
        .desktopInput(.search)
    }
}

extension Binding where Value == MemorySettingsEditor {
    // A pending text edit or Escape belongs to the note version that opened
    // the field. Do not replay it into a different note or a resolved conflict.
    @MainActor func noteField<Field>(_ key: WritableKeyPath<ContextNote, Field>, for draft: ContextNote) -> Binding<Field> {
        Binding<Field>(get: {
            guard let current = wrappedValue.draft, current.id == draft.id, current.version == draft.version else {
                return draft[keyPath: key]
            }
            return current[keyPath: key]
        }, set: { value in
            guard wrappedValue.draft?.id == draft.id, wrappedValue.draft?.version == draft.version else { return }
            wrappedValue.draft?[keyPath: key] = value
        })
    }
}

private struct MemorySettingsPage: View {
    let workspace: Workspace
    let initial: ContextScope
    let message: Message?
    let excerpt: String?
    let session: ChatSession
    let reveal: ContextCitation?
    let fixedScope: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var editor: MemorySettingsEditor
    @ViewState private var search = ""
    @FocusState private var creating: Bool
    @FocusState private var addFocused: Bool
    @ViewState private var selection: TextSelection?
    @ViewState private var failure: String?
    @ViewState private var readFailure: String?
    @ViewState private var deletion: ContextNote?
    @ViewState private var owner: MemoryOwner?
    @ViewState private var pausing: ContextScope?
    @ViewState private var saving = false
    @ViewState private var refresh = 0
    @ViewState private var dirty = false
    @ViewState private var blocked = false
    @ViewState private var saveTask: Task<Void, Never>?

    init(workspace: Workspace, initial: ContextScope, message: Message?, excerpt: String?,
         session: ChatSession, reveal: ContextCitation?, fixedScope: Bool) {
        self.reveal = reveal
        self.fixedScope = fixedScope
        self.workspace = workspace
        self.initial = initial
        self.message = message
        self.excerpt = excerpt
        self.session = session
        _editor = ViewState(initialValue: MemorySettingsEditor(initial: initial, message: message, excerpt: excerpt))
    }

    private var options: MemoryScopeOptions {
        MemoryScopeOptions(state: workspace.state, initial: initial, message: message)
    }

    private var scopes: [ContextScope] { options.scopes }

    var body: some View {
        Group {
            if reveal != nil {
                VStack(alignment: .leading, spacing: 0) {
                    ReadingHeader(title: L10n.text("Memory"), identifier: "chat-source-memory",
                                  back: { navigate(.cancel) }) { navigate(.cancel) }.padding(12)
                    page
                }
                .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $editor.pending) { destination in
                    navigate(destination, discarding: true)
                }
            } else if message == nil {
                page
                    .alert(L10n.text("Discard unsaved changes?"), isPresented: Binding(
                        get: { editor.pending != nil }, set: { if !$0 { editor.pending = nil } }
                    ), presenting: editor.pending) { destination in
                        Button(L10n.text("Keep editing"), role: .cancel) { editor.pending = nil }
                        Button(L10n.text("Discard changes"), role: .destructive) {
                            navigate(destination, discarding: true)
                        }
                    }
            } else {
                page
                    .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $editor.pending) { destination in
                        navigate(destination, discarding: true)
                    }
                    .managementSheetSize(messageSize)
                    .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                                          disabled: saving || deletion != nil || blocked || editor.pending != nil) {
                        navigate(.cancel)
                    }
            }
        }
        .task(id: ReadKey(session: session, revision: workspace.state.revision, refresh: refresh, saving: saving)) {
            if !saving { await reload() }
        }
        .onDisappear { saveTask?.cancel() }
        .onChange(of: scopes) { previous, options in
            if !options.contains(editor.scope) || (previous.isEmpty && message != nil) {
                saveTask?.cancel()
                saving = false
                // A removed destination must never redirect an outstanding edit
                // to the global scope. Keep the leave guard until explicit discard.
                if message != nil || !editor.dirty {
                    selection = nil
                    editor = MemorySettingsEditor(initial: initial, message: options.isEmpty ? nil : message, excerpt: excerpt)
                } else {
                    editor.pending = nil
                }
                deletion = nil
                search = ""
                failure = nil
                readFailure = nil
                refresh += 1
            }
        }
        .onChange(of: session) {
            saveTask?.cancel()
            saving = false
            deletion = nil
            refresh += 1
        }
        .sheet(item: $owner) { source in
            MemoryOriginSheet(workspace: workspace, owner: source)
        }
    }

    private var messageSize: CGSize {
        let size = ManagementLayout.preferred(NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow)
        return CGSize(width: min(size.width, 520 + max(0, typography.uiSize - 13) * 12),
                      height: min(size.height, 420 + max(0, typography.uiSize - 13) * 16))
    }

    private var page: some View {
        let available = scopes.contains(editor.scope)
        return VStack(alignment: .leading, spacing: 0) {
            if available {
                ScrollViewReader { proxy in
                    ScrollView {
                        DesktopSettingsGroups {
                            if let message, message.isUser, let excluded = editor.settings?.excluded {
                                automaticContext(message, excluded: excluded.contains(message.id))
                            }
                            if options.canChoose && !fixedScope { scopeControl }
                            if let draft = editor.draft { fields(draft).id(draft.version).id(draft.id) }
                            if let settings = editor.settings, message == nil { overview(settings) }
                            if editor.settings == nil && readFailure == nil { ProgressView().controlSize(.small) }
                        }
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("memory-top")
                    }
                    .onChange(of: editor.draft?.id) { _, id in
                        if id != nil {
                            proxy.scrollTo("memory-top", anchor: .top)
                            if editor.draft?.version == 0 && message == nil { creating = true }
                        }
                    }
                    .onChange(of: addFocused) { _, focused in
                        if focused { proxy.scrollTo("memory-add", anchor: .center) }
                    }
                }
            } else {
                ContentUnavailableView(L10n.text("This memory scope is no longer available."), systemImage: "exclamationmark.triangle")
            }
            if let problem = failure ?? readFailure, available {
                SettingsPairLayout(labelWidthLimit: 240) {
                    ScrollView {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 80)
                    Button(L10n.text("Reload")) { failure = nil; refresh += 1 }
                        .accessibilityIdentifier("memory-reload")
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
            }
            if editor.draft != nil || message != nil || saving {
                Divider().overlay(palette.edge.color)
                HStack {
                    if saving { ProgressView().controlSize(.small) }
                    Spacer(minLength: 4)
                    if editor.draft != nil || message != nil {
                        Button(L10n.text("Cancel")) { navigate(.cancel) }
                            .keyboardShortcut(.cancelAction)
                        if available, let draft = editor.draft {
                            saveButton(draft)
                        }
                    }
                }.padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlat)
        .disabled(saving)
        .preference(key: SettingsDraftKey.self, value: editor.dirty)
        .preference(key: SettingsBusyKey.self, value: saving || deletion != nil || pausing != nil)
        .alert(ccText("Pause automatic chat lookup?", "暂停自动查阅聊天？"),
               isPresented: Binding(get: { pausing != nil }, set: { if !$0 { pausing = nil } }),
               presenting: pausing) { scope in
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(ccText("Pause", "暂停")) {
                guard editor.scope == scope else { return }
                submit(.automatic(scope, false))
            }
        } message: { scope in
            Text(verbatim: scopeTitle(scope) + "\n\n" + ccText(
                "Pausing limits on-demand lookup of these chats. Home temporarily hides related tasks and answers. Saved memories, history in the same chat and eligible manual references remain available. To pause reminders only, go to Home.",
                "暂停后，系统将限制对这些聊天的按需查阅，主页也会暂时隐藏相关任务和回答。已保存的记忆、当前聊天的历史和符合条件的手动引用仍可使用。只想暂停提醒？请前往主页。"))
        }
        .alert(removalTitle,
               isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
               presenting: deletion) { note in
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(removalAction(note), role: .destructive) {
                guard editor.canForget(note) else {
                    failure = L10n.text("These settings changed. Refresh before saving.")
                    return
                }
                submit(.forget(note.id))
            }
        } message: { note in
            Text(verbatim: removalMessage(note))
        }
    }

    private func saveButton(_ draft: ContextNote) -> some View {
        let selected = message == nil ? nil : selection?.memoryExcerpt(in: draft.value)
        var review = editor
        if let selected { review.draft?.value = selected }
        let label: String
        if selected != nil { label = ccText("Save selection", "保存所选内容") }
        else if let message, message.text == draft.value { label = ccText("Save full message", "保存整条消息") }
        else { label = L10n.text("Save") }
        return Button(label) {
            guard editor.draft?.id == draft.id, editor.draft?.value == draft.value else { return }
            if let selected {
                selection = nil
                editor.draft?.value = selected
            }
            submit(.save(draft), savingDraft: draft.id)
        }
        .buttonStyle(.desktopFlatProminent)
        .disabled(!review.valid || editor.settings == nil)
        .accessibilityIdentifier("memory-save")
    }

    private var removalTitle: String {
        if deletion?.type == .instruction { return ccText("Delete these instructions?", "删除这条常驻指令？") }
        return deletion?.status == .candidate ? L10n.text("Reject this suggestion?") : L10n.text("Delete this memory?")
    }

    private func removalAction(_ note: ContextNote) -> String {
        if note.type == .instruction { return L10n.text("Delete") }
        return note.status == .candidate ? L10n.text("Reject") : L10n.text("Forget")
    }

    private func removalMessage(_ note: ContextNote) -> String {
        let preview = String(note.value.prefix(160)) + (note.value.count > 160 ? "…" : "")
        let effect: String
        if note.type == .instruction {
            effect = ccText("Future replies here will no longer use these instructions. Existing chats are kept.",
                            "此处的新回复将不再使用这条指令。已有对话会保留。")
        } else if note.source != nil {
            let kept = ccText("The original chat and separately saved entries remain. Suggestions and summaries from this message are cleared.",
                              "会一并清除由同一消息生成的建议和摘要。原问答和其他单独保存的条目仍保留。")
            if editor.settings?.excluded != nil, let chat = workspace.state.chats.first(where: {
                $0.archivedAt == nil && $0.messages.contains { $0.id == note.source && ChatTurnSources.mayReference($0) }
            }) {
                let name = scopeTitle(.chat(chat.id))
                effect = kept + "\n" + ccText("To stop automatic reuse, open the user message’s menu in \(name). Choose Memory and automatic context and turn off automatic use.",
                                              "如需停止自动使用原问答，请在\(name)中打开原用户消息的菜单，选「记忆与自动上下文」，关闭「允许自动使用这轮问答」。")
            } else {
                effect = kept + "\n" + ccText("Forgetting this memory does not exclude the original exchange from future replies.",
                                              "遗忘此条记忆不会排除原问答。")
            }
        } else {
            effect = L10n.text("Forgetting a memory keeps the original chat.")
        }
        let history = ccText("Home history that depends on removed sources is permanently deleted. Content already sent to a model cannot be recalled.",
                             "主页中依赖已移除来源的历史记录将永久删除。已发给模型的内容无法收回。")
        return [scopeTitle(note.scope), preview, effect, history].joined(separator: "\n\n")
    }

    private func scopeTitle(_ scope: ContextScope) -> String {
        scope.scopeTitle(in: workspace.state)
    }

    private func scopeParent(_ scope: ContextScope) -> String? {
        guard let parents = MemoryScopeOptions.parents(of: scope, in: workspace.state) else { return nil }
        let names = parents.filter { $0 != .global }.map(scopeTitle)
        return names.isEmpty ? nil : names.joined(separator: ccText(", ", "，"))
    }

    private var scopeControl: some View {
        DesktopPicker(L10n.text("Scope"),
                      selection: Binding(get: { editor.scope }, set: { navigate(.scope($0)) }),
                      options: scopes.map { DesktopOption($0, scopeTitle($0), detail: scopeParent($0)) })
            .accessibilityIdentifier("memory-scope")
    }

    private func openParent(_ scope: ContextScope) {
        guard !saving, session == ChatSession(workspace),
              MemoryScopeOptions.parents(of: editor.scope, in: workspace.state)?.contains(scope) == true else { return }
        owner = MemoryOwner(id: scope, session: session, origin: editor.scope)
    }

    @ViewBuilder
    private func overview(_ settings: MemorySettings) -> some View {
        let groups = MemorySections(settings, scope: editor.scope, search: search)
        DesktopSettingsGroup {
            VStack(alignment: .leading, spacing: 6) {
                Text(editor.scope.memoryEffect).desktopUIFont(.callout)
                Toggle(L10n.text("Allow automatic chat lookup"), isOn: Binding(
                    get: { !settings.disabled.contains(editor.scope) }, set: { on in
                        if on { submit(.automatic(editor.scope, true)) } else { pausing = editor.scope }
                    }
                )).toggleStyle(.switch).accessibilityIdentifier("memory-automatic")
                if let parent = MemoryScopeOptions.disabledParent(of: editor.scope, state: workspace.state,
                                                                 disabled: settings.disabled) {
                    let name = scopeTitle(parent)
                    Text(ccText("Paused in \(name). Automatic chat lookup is paused here. Your setting stays on.",
                                "\(name)已暂停，当前不会自动查阅这里的聊天。本级仍保留开启偏好。"))
                        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                    Button(parent == .global ? ccText("Open workspace settings", "前往工作区设置")
                           : ccText("Open settings for \(name)", "前往\(name)设置")) {
                        openParent(parent)
                    }.desktopLink().desktopUIFont(.callout).accessibilityIdentifier("memory-paused-parent")
                } else if settings.disabled.contains(editor.scope) {
                    Text(ccText("Paused here. Saved memories and this chat’s history can still be used.",
                                "此处已暂停。已保存的记忆与同一对话的历史仍可使用。"))
                        .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                } else {
                    Text(verbatim: editor.scope.lookupEffect)
                        .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                }
            }
            if editor.scope != .global {
                MemoryInheritance(state: workspace.state, scope: editor.scope, settings: settings, open: openParent)
                    .id(editor.scope)
            }
            if initial == .global && editor.canClearRefinement {
                VStack(alignment: .leading, spacing: 6) {
                    Text(ccText("Local memory refinement (legacy setting)", "本地记忆提炼（旧版设置）")).desktopUIFont(.callout)
                    Text(ccText("This version doesn’t generate memory suggestions while idle. Clearing this setting keeps saved memories and existing suggestions. You can still save memories manually and review suggestions.",
                                "本版本不会在空闲时生成记忆建议。清除旧设置不会删除已保存的记忆或已有建议。你仍可手动保存记忆、核对建议。"))
                        .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(ccText("Clear old setting", "清除旧设置")) {
                        guard settings.revision == editor.settings?.revision else { return }
                        submit(.refinement(nil))
                    }.accessibilityIdentifier("memory-clear-refinement")
                }
            }
        }
        // Keep the single instruction within reach above any growing list.
        // In an empty scope, lead with the common Add memory action instead.
        let hasContent = groups.showsSearch || !groups.instructions.isEmpty
        if hasContent { instructions(groups) }
        memories(groups)
        if !hasContent { instructions(groups) }
    }

    @ViewBuilder
    private func instructions(_ groups: MemorySections) -> some View {
        if editor.supportsInstructions && editor.draft?.type != .instruction {
            if groups.instructions.isEmpty {
                SettingsPairLayout {
                    DesktopSectionHeader(L10n.text("Standing instructions"))
                    Button(L10n.text("Add instructions")) { navigate(.add(.instruction)) }
                        .accessibilityIdentifier("memory-add-instructions")
                }
            } else {
                DesktopSettingsGroup(L10n.text("Standing instructions")) {
                    ForEach(groups.instructions) { note in row(note) }
                }
            }
        }
    }

    @ViewBuilder
    private func memories(_ groups: MemorySections) -> some View {
        let adding = editor.draft?.version == 0 && editor.draft?.type == .fact
        if !adding || groups.showsSearch {
            VStack(alignment: .leading, spacing: 12) {
                SettingsPairLayout {
                    DesktopSectionHeader(groups.candidates.isEmpty ? L10n.text("Saved memory") : L10n.text("Memory"))
                    if !adding {
                        Button(L10n.text("Add memory")) { navigate(.add(.fact)) }
                            .buttonStyle(editor.draft == nil ? .desktopFlatProminent : .desktopFlat)
                            .focusable(true)
                            .focused($addFocused)
                            .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                                navigate(.add(.fact))
                                return .handled
                            }
                            .id("memory-add")
                            .accessibilityIdentifier("memory-add")
                    }
                }
                if groups.showsSearch {
                    MemorySettingsSearch(search: $search)
                    if groups.noMatches {
                        Text(L10n.text("No matching memories.")).foregroundStyle(palette.secondary.color)
                    }
                }
                if !groups.candidates.isEmpty {
                    DesktopSettingsGroup(L10n.text("Suggested memories")) {
                        ForEach(groups.candidates) { note in row(note) }
                    }
                }
                if !groups.saved.isEmpty {
                    DesktopSettingsGroup(groups.candidates.isEmpty ? nil : L10n.text("Saved memory")) {
                        ForEach(groups.saved) { note in row(note) }
                    }
                }
            }
        }
    }

    private func automaticContext(_ message: Message, excluded: Bool) -> some View {
        DesktopSettingsGroup {
            Toggle(ccText("Use this exchange in automatic context", "允许自动使用这轮问答"),
                   isOn: Binding(get: { !excluded }, set: { submit(.exclude(message.id, !$0)) }))
                .toggleStyle(.switch).disabled(saving)
                .accessibilityIdentifier("memory-exchange-automatic")
            Text(ccText("Turning this off permanently deletes Home history that depends on this exchange and clears its existing automatic suggestions and summaries. The chat and separately saved memories remain. You can still reference eligible originals manually on this Mac.",
                        "关闭后，依赖这轮问答的主页历史记录将永久删除，已有的相关自动建议和摘要也会清除。聊天和单独保存的记忆会保留。符合条件的原文仍可在本机手动引用。"))
                .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ note: ContextNote) -> some View {
        let long = note.value.count > 120 || note.value.filter(\.isNewline).count > 3
        return VStack(alignment: .leading, spacing: 6) {
            if note.source != nil && !note.eligible {
                Text(ccText("From a chat · Local only", "来自对话 · 仅限本地"))
                    .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
            }
            if let date = note.expires {
                let when = date.formatted(.dateTime.locale(L10n.locale).year().month().day().hour().minute())
                Text(verbatim: date > .now ? ccText("Expires \(when)", "有效至 \(when)") : ccText("Expired \(when)", "已于 \(when) 到期"))
                    .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
            }
            if note.type != .instruction && !note.topic.isEmpty {
                Text(verbatim: note.automatic && note.topic == "latest" ? L10n.text("Latest chat goal") : note.topic)
                    .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
            }
            if long { noteActions(note) }
            if long && note.type == .instruction {
                MemoryInstructionText(value: note.value).id(note.version)
            } else {
                Text(verbatim: note.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if !long { noteActions(note) }
        }.accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func noteActions(_ note: ContextNote) -> some View {
        if editor.draft?.id != note.id {
            SettingsActions {
                if note.status == .candidate, (note.expires ?? .distantFuture) > .now {
                    Button(L10n.text("Accept")) { submit(.save(note)) }
                }
                Button(L10n.text("Edit")) { navigate(.edit(note.id)) }
                Button(removalAction(note), role: .destructive) {
                    deletion = note
                }
            }
        }
    }

    private func fields(_ draft: ContextNote) -> some View {
        let fixedChat = message != nil && !options.canChoose
        var reviewed = editor
        if message != nil, let selected = selection?.memoryExcerpt(in: draft.value) {
            reviewed.draft?.value = selected
        }
        let valid = reviewed.valid
        let title: String
        if fixedChat { title = scopeTitle(editor.scope) }
        else if message != nil { title = L10n.text("Review before saving") }
        else if draft.type == .instruction { title = L10n.text("Standing instructions") }
        else { title = draft.version == 0 ? L10n.text("Add memory") : L10n.text("Edit memory") }
        return DesktopSettingsGroup(title) {
            if draft.type != .instruction {
                if draft.version == 0 && message == nil {
                    TextField(L10n.text("Topic"), text: $editor.noteField(\.topic, for: draft))
                        .frame(idealWidth: typography.uiSize * 24, maxWidth: .infinity)
                        .desktopInput(.regular, label: ccText("Topic (optional)", "主题（可选）"))
                        .accessibilityIdentifier("memory-topic")
                } else {
                    DesktopEditableField(L10n.text("Topic"), text: $editor.noteField(\.topic, for: draft))
                        .accessibilityIdentifier("memory-topic")
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                if draft.version == 0 {
                    Text(L10n.text("Content"))
                    TextEditor(text: $editor.noteField(\.value, for: draft), selection: $selection)
                        .focused($creating)
                        .frame(height: typography.uiSize * 6)
                        .desktopInput(.multiline)
                        .accessibilityLabel(L10n.text("Content"))
                        .accessibilityIdentifier("memory-content")
                } else {
                    DesktopEditableField(L10n.text("Content"), text: $editor.noteField(\.value, for: draft),
                                         kind: .multiline, lines: 3...10)
                        .accessibilityIdentifier("memory-content")
                }
                if message != nil, excerpt != nil, draft.value.isEmpty {
                    Text(ccText("The selection is unavailable. Enter what you want to remember.",
                                "所选内容不可用，请输入要保存的内容。"))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                } else if !valid && !editor.conflict && !draft.value.isEmpty {
                    Text(L10n.text("Enter up to 2,000 characters for the memory and 100 for its topic."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
                if editor.conflict {
                    Text(L10n.text("This memory changed or was removed. Review your draft before saving."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    if let current = editor.current {
                        if !current.topic.isEmpty && current.type != .instruction {
                            SettingsDetail(L10n.text("Topic"), value: current.topic)
                        }
                        SettingsDetail(L10n.text("Content"), value: current.value)
                        SettingsActions {
                            Button(L10n.text("Keep my draft")) { editor.resolveConflict(keepDraft: true) }
                            Button(L10n.text("Use synced value")) { editor.resolveConflict(keepDraft: false) }
                        }
                    }
                }
            }
            if draft.source == nil {
                Toggle(L10n.text("Eligible for cloud approval"), isOn: $editor.noteField(\.eligible, for: draft))
                    .toggleStyle(.switch)
                Text(ccText("Saving this setting doesn’t send the content to a cloud model. Permissions and privacy restrictions still apply.",
                            "保存此设置不会将内容发给云端模型。发送前仍须满足授权和隐私保护要求。"))
                    .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
            }
            let expiry = $editor.noteField(\.expires, for: draft)
            Toggle(ccText("Set expiration", "设置到期时间"), isOn: Binding(
                get: { expiry.wrappedValue != nil },
                set: { expiry.wrappedValue = $0 ? .now.addingTimeInterval(86400) : nil }))
                .toggleStyle(.switch).accessibilityIdentifier("memory-expiry-toggle")
            if let date = draft.expires {
                DatePicker(ccText("Expires", "到期时间"), selection: Binding(
                    get: { expiry.wrappedValue ?? date }, set: { expiry.wrappedValue = $0 }))
                    .accessibilityIdentifier("memory-expiry")
            }
        }
    }

    private func navigate(_ destination: MemorySettingsEditor.Destination, discarding: Bool = false) {
        guard !saving else { return }
        if case .scope(let target) = destination, !scopes.contains(target) { return }
        let old = editor.scope
        editor.navigate(destination, discarding: discarding)
        if editor.pending == nil {
            failure = nil
            if destination == .cancel, message == nil, !scopes.contains(editor.scope) {
                editor = MemorySettingsEditor(initial: initial)
                refresh += 1
            }
            if message == nil { selection = nil }
            if old != editor.scope { search = "" }
            if (message != nil || reveal != nil) && destination == .cancel { dismiss() }
        }
    }

    private struct ReadKey: Equatable {
        let session: ChatSession
        let revision: Int
        let refresh: Int
        let saving: Bool
    }

    private func reload() async {
        guard !Task.isCancelled, session == ChatSession(workspace), scopes.contains(editor.scope) else { return }
        if editor.settings != nil {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard !Task.isCancelled, session == ChatSession(workspace), !saving else { return }
        }
        do {
            let result: MemorySettings = try await workspace.authenticated().get(["context", "memory"])
            guard !Task.isCancelled, session == ChatSession(workspace), !saving else { return }
            let initialLoad = editor.settings == nil
            editor.receive(result)
            if initialLoad, let reveal, !editor.open(reveal, scopes: scopes) {
                failure = ccText("This memory changed or expired. Review the current entries.",
                                 "此记忆已更改或到期，请查看当前条目。")
            }
            readFailure = nil
        } catch {
            guard !Task.isCancelled, session == ChatSession(workspace), !saving else { return }
            readFailure = L10n.error(error.localizedDescription)
        }
    }

    private func submit(_ change: MemoryChange, savingDraft: UUID? = nil) {
        guard !saving, scopes.contains(editor.scope), session == ChatSession(workspace),
              let edit = editor.request(change) else { return }
        saving = true
        failure = nil
        saveTask = Task {
            defer { if !Task.isCancelled { saving = false } }
            guard !Task.isCancelled, session == ChatSession(workspace), scopes.contains(editor.scope) else { return }
            do {
                let result: MemorySettings = try await workspace.authenticated().post(["context", "memory"], body: edit)
                guard !Task.isCancelled, session == ChatSession(workspace), scopes.contains(editor.scope) else { return }
                editor.receive(result, savedDraft: savingDraft)
                if let savingDraft, !search.isEmpty {
                    let shown = MemorySections(result, scope: editor.scope, search: search)
                    if !shown.contains(savingDraft) { search = "" }
                }
                if message != nil, savingDraft != nil { dismiss() }
            } catch {
                guard !Task.isCancelled, session == ChatSession(workspace) else { return }
                failure = L10n.error(error.localizedDescription)
            }
        }
    }
}

private struct MemoryInstructionText: View {
    let value: String
    @ViewState private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(expanded ? ccText("Collapse", "收起") : ccText("Read full instructions", "查看完整指令")) {
                expanded.toggle()
            }
            .buttonStyle(.desktopFlat)
            .accessibilityValue(expanded ? L10n.text("Expanded") : L10n.text("Collapsed"))
            Text(verbatim: value)
                .lineLimit(expanded ? nil : 3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

extension TextSelection {
    /// A caret leaves the reviewed draft unchanged. Invalid offsets must not
    /// turn an attempted excerpt into permission to save the whole message.
    func memoryExcerpt(in value: String) -> String? {
        let parts: [Range<String.Index>]
        switch indices {
        case .selection(let range):
            guard !range.isEmpty else { return nil }
            parts = [range]
        case .multiSelection(let ranges): parts = Array(ranges.ranges)
        @unknown default: return ""
        }
        guard parts.allSatisfy({ range in
            range.lowerBound >= value.startIndex && range.upperBound <= value.endIndex &&
                range.lowerBound.samePosition(in: value) != nil && range.upperBound.samePosition(in: value) != nil
        }) else { return "" }
        return parts.map { String(value[$0]) }.joined(separator: "\n")
    }
}
