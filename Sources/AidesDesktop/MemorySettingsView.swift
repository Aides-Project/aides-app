import AidesCore
import SwiftUI

struct MemorySettingsView: View {
    let workspace: Workspace
    var initial: ContextScope = .global
    var message: Message?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let session = ChatSession(workspace) {
                MemorySettingsPage(workspace: workspace, initial: initial, message: message, session: session)
                    .id(workspace.workspaceResetRevision)
                    .id(workspace.deviceID)
                    .id(initial)
                    .id(message?.id)
            } else {
                ContentUnavailableView(L10n.text("Not connected"), systemImage: "wifi.slash")
                if message != nil { Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction) }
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
    let session: ChatSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var editor: MemorySettingsEditor
    @ViewState private var search = ""
    @ViewState private var failure: String?
    @ViewState private var readFailure: String?
    @ViewState private var deletion: ContextNote?
    @ViewState private var saving = false
    @ViewState private var refresh = 0
    @ViewState private var dirty = false
    @ViewState private var blocked = false
    @ViewState private var saveTask: Task<Void, Never>?

    init(workspace: Workspace, initial: ContextScope, message: Message?, session: ChatSession) {
        self.workspace = workspace
        self.initial = initial
        self.message = message
        self.session = session
        _editor = ViewState(initialValue: MemorySettingsEditor(initial: initial, message: message))
    }

    private var scopes: [ContextScope] {
        MemoryScopeOptions(state: workspace.state, initial: initial, message: message).scopes
    }

    var body: some View {
        Group {
            if message == nil {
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
                editor = MemorySettingsEditor(initial: initial, message: options.isEmpty ? nil : message)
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
                            scopeControl.id("scope")
                            if let draft = editor.draft { fields(draft).id(draft.version).id(draft.id) }
                            if let settings = editor.settings, message == nil { overview(settings) }
                            if editor.settings == nil && readFailure == nil { ProgressView().controlSize(.small) }
                        }
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: editor.draft?.id) { _, id in
                        if id != nil { proxy.scrollTo("scope", anchor: .top) }
                    }
                }
            } else {
                ContentUnavailableView(L10n.text("This memory scope is no longer available."), systemImage: "exclamationmark.triangle")
            }
            Divider().overlay(palette.edge.color)
            if let problem = failure ?? readFailure {
                ScrollView {
                    Text(verbatim: problem).foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 64)
                    .padding(.horizontal, 18).padding(.top, 8)
            }
            HStack {
                if available && (message == nil || failure != nil || readFailure != nil) {
                    Button(L10n.text("Reload")) { failure = nil; refresh += 1 }
                        .accessibilityIdentifier("memory-reload")
                }
                if saving { ProgressView().controlSize(.small) }
                Spacer(minLength: 4)
                if editor.draft != nil || message != nil {
                    Button(L10n.text("Cancel")) { navigate(.cancel) }
                        .keyboardShortcut(.cancelAction)
                    if available, let draft = editor.draft {
                        Button(L10n.text("Save")) { submit(.save(draft), savingDraft: draft.id) }
                            .buttonStyle(.desktopFlatProminent)
                            .disabled(!editor.valid || editor.settings == nil)
                            .accessibilityIdentifier("memory-save")
                    }
                }
            }.padding(.horizontal, 18).padding(.vertical, 12)
        }
        .desktopUIFont(.body)
        .disabled(saving)
        .preference(key: SettingsDraftKey.self, value: editor.dirty)
        .preference(key: SettingsBusyKey.self, value: saving || deletion != nil)
        .alert(deletion?.status == .candidate ? L10n.text("Reject this suggestion?") : L10n.text("Delete this memory?"),
               isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
               presenting: deletion) { note in
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(note.status == .candidate ? L10n.text("Reject") : L10n.text("Forget"), role: .destructive) {
                guard editor.settings?.notes.contains(where: { $0.id == note.id && $0.version == note.version }) == true else {
                    failure = L10n.text("These settings changed. Refresh before saving.")
                    return
                }
                submit(.forget(note.id))
            }
        } message: { note in
            Text(verbatim: String(note.value.prefix(160)) + "\n\n" + L10n.text("Forgetting a memory keeps the original chat."))
        }
    }

    private func scopeTitle(_ scope: ContextScope) -> String {
        switch scope {
        case .global: return L10n.text("Global")
        case .area(let id):
            return L10n.text("Area") + " · " + (workspace.state.areas.first { $0.id == id }?.name ?? "")
        case .project(let id):
            let project = workspace.state.projects.first { $0.id == id }
            return L10n.text("Project") + " · " + (project?.name ?? "") + areaSuffix(project?.areaID)
        case .chat(let id):
            guard let chat = workspace.state.chats.first(where: { $0.id == id }) else { return L10n.text("Chat") }
            let project = workspace.state.projects.first { $0.id == chat.projectID }
            return L10n.text("Chat") + " · " + chatTitle(chat) + (project.map { " · " + $0.name } ?? "")
                + areaSuffix(project?.areaID ?? chat.areaID)
        }
    }

    private func areaSuffix(_ id: UUID?) -> String {
        workspace.state.areas.first { $0.id == id }.map { " · " + $0.name } ?? ""
    }

    @ViewBuilder
    private var scopeControl: some View {
        if scopes.count > 1 {
            DesktopPicker(L10n.text("Scope"),
                          selection: Binding(get: { editor.scope }, set: { navigate(.scope($0)) }),
                          options: scopes.map { DesktopOption($0, scopeTitle($0)) })
                .accessibilityIdentifier("memory-scope")
        } else {
            SettingsDetail(L10n.text("Scope"), value: scopeTitle(editor.scope))
        }
    }

    @ViewBuilder
    private func overview(_ settings: MemorySettings) -> some View {
        let groups = MemorySections(settings, scope: editor.scope, search: search)
        DesktopSettingsGroup {
            Toggle(L10n.text("Automatic chat memory"), isOn: Binding(
                get: { !settings.disabled.contains(editor.scope) }, set: { submit(.automatic(editor.scope, $0)) }
            )).toggleStyle(.switch).accessibilityIdentifier("memory-automatic")
            if initial == .global && editor.scope == .global {
                VStack(alignment: .leading, spacing: 6) {
                    DesktopPicker(L10n.text("Local refinement"), selection: Binding(
                        get: { settings.refinementModelID }, set: { submit(.refinement($0)) }
                    ), options: LocalModelChoices.refinement.options(for: settings.refinementModelID, in: workspace.state.models))
                    Text(L10n.text("When idle, use the local model to suggest quotes for review."))
                        .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                }
            }
        }
        VStack(alignment: .leading, spacing: 12) {
            MemorySettingsSearch(search: $search)
            if !groups.candidates.isEmpty {
                DesktopSettingsGroup(L10n.text("Suggested memories")) {
                    ForEach(groups.candidates) { note in row(note) }
                }
            }
        }
        VStack(alignment: .leading, spacing: 12) {
            SettingsActions {
                DesktopSectionHeader(L10n.text("Saved memory"))
                Button(L10n.text("Add memory")) { navigate(.add(.fact)) }.accessibilityIdentifier("memory-add")
            }
            if groups.saved.isEmpty {
                Text(search.isEmpty ? L10n.text("No saved memory.") : L10n.text("No matching memories."))
                    .foregroundStyle(palette.secondary.color)
            } else {
                DesktopSettingsGroup {
                    ForEach(groups.saved) { note in row(note) }
                }
            }
            Text(L10n.text("Forgetting a memory keeps the original chat."))
                .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
        }
        if editor.supportsInstructions {
            DesktopSettingsGroup(L10n.text("Standing instructions")) {
                if groups.instructions.isEmpty {
                    Button(L10n.text("Add instructions")) { navigate(.add(.instruction)) }
                }
                ForEach(groups.instructions) { note in row(note) }
            }
        }
    }

    private func row(_ note: ContextNote) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if note.type != .instruction && !note.topic.isEmpty {
                Text(verbatim: note.automatic && note.topic == "latest" ? L10n.text("Latest chat goal") : note.topic)
                    .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
            }
            Text(verbatim: note.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            SettingsActions {
                if note.status == .candidate {
                    Button(L10n.text("Accept")) { submit(.save(note)) }
                }
                Button(L10n.text("Edit")) { navigate(.edit(note.id)) }
                Button(note.status == .candidate ? L10n.text("Reject") : L10n.text("Forget"), role: .destructive) {
                    deletion = note
                }
            }.disabled(editor.draft?.id == note.id)
        }.accessibilityElement(children: .contain)
    }

    private func fields(_ draft: ContextNote) -> some View {
        DesktopSettingsGroup(draft.type == .instruction ? L10n.text("Standing instructions") : L10n.text("Review before saving")) {
            if draft.type != .instruction {
                DesktopEditableField(L10n.text("Topic"), text: $editor.noteField(\.topic, for: draft))
                    .accessibilityIdentifier("memory-topic")
            }
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(L10n.text("Content"), text: $editor.noteField(\.value, for: draft),
                                     kind: .multiline, lines: 3...10)
                    .accessibilityIdentifier("memory-content")
                if !editor.valid && !editor.conflict && !draft.value.isEmpty {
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
            if old != editor.scope { search = "" }
            if message != nil && destination == .cancel { dismiss() }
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
            editor.receive(result)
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
                if message != nil, savingDraft != nil { dismiss() }
            } catch {
                guard !Task.isCancelled, session == ChatSession(workspace) else { return }
                failure = L10n.error(error.localizedDescription)
            }
        }
    }
}
