import AidesCore
import SwiftUI

struct MemorySettingsView: View {
    let workspace: Workspace
    var initial: ContextScope = .global
    var message: Message?
    @ViewState private var scope: ContextScope = .global
    @ViewState private var settings: MemorySettings?
    @ViewState private var draft: ContextNote?
    @ViewState private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(DesktopWarning()) }
            if let settings {
                Section {
                    Picker(L10n.text("Scope"), selection: $scope) {
                        Text(L10n.text("Global")).tag(ContextScope.global)
                        ForEach(workspace.state.areas) { Text(L10n.text("Area") + " · " + $0.name).tag(ContextScope.area($0.id)) }
                        ForEach(workspace.state.projects) { Text(L10n.text("Project") + " · " + $0.name).tag(ContextScope.project($0.id)) }
                        ForEach(workspace.state.chats) { Text(L10n.text("Chat") + " · " + chatTitle($0)).tag(ContextScope.chat($0.id)) }
                    }.disabled(draft != nil && message == nil).desktopSelectionControl()
                    if message == nil {
                        Toggle(L10n.text("Automatic chat memory"), isOn: Binding(get: { !settings.disabled.contains(scope) },
                            set: { edit(.automatic(scope, $0)) })).toggleStyle(.switch)
                        if scope == .global {
                            Picker(L10n.text("Local refinement"), selection: Binding(get: { settings.refinementModelID },
                                set: { edit(.refinement($0)) })) {
                                Text(L10n.text("Off")).tag(UUID?.none)
                                ForEach(workspace.state.models.filter { $0.supportsLocalReview }) { model in
                                    Text(model.name).tag(Optional(model.id))
                                }
                            }.desktopSelectionControl()
                            Text(L10n.text("When idle, use the local model to suggest quotes for review."))
                                .desktopUIFont(.caption).foregroundStyle(.secondary)
                        }
                        Button(L10n.text("Add memory")) { draft = ContextNote(scope: scope, value: "") }
                        if supportsRequirements {
                            Button(L10n.text("Standing instructions")) {
                                draft = settings.notes.first { $0.scope == scope && $0.type == .instruction }
                                    ?? ContextNote(scope: scope, type: .instruction, value: "")
                            }
                        }
                    }
                }
                if let draft { editor(draft) }
                if message == nil {
                    Section {
                        ForEach(settings.notes.filter { $0.scope == scope }) { note in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(note.type == .instruction ? L10n.text("Standing instructions") :
                                         note.automatic && note.topic == "latest" ? L10n.text("Latest chat goal") : note.topic)
                                    .desktopUIFont(.caption).foregroundStyle(.secondary)
                                Text(note.value).textSelection(.enabled)
                                HStack {
                                    if note.status == .candidate {
                                        Button(L10n.text("Accept")) {
                                            var copy = note
                                            copy.status = .confirmed
                                            edit(.save(copy))
                                        }
                                    }
                                    Button(L10n.text("Edit")) { draft = note }
                                    Button(note.status == .candidate ? L10n.text("Reject") : L10n.text("Forget"), role: .destructive) {
                                        edit(.forget(note.id))
                                    }
                                }
                            }
                        }
                    } footer: {
                        Text(L10n.text("Forgetting a memory keeps the original chat."))
                    }
                }
            }
            Button(L10n.text("Reload")) { Task { await reload() } }
        }
        .formStyle(.grouped)
        .preference(key: SettingsDraftKey.self, value: draft != nil)
        .task {
            scope = initial
            if let message { draft = ContextNote(scope: initial, value: message.text, source: message.id) }
            await reload()
        }
    }

    private var supportsRequirements: Bool {
        switch scope { case .area, .project: true; default: false }
    }

    private func editor(_ note: ContextNote) -> some View {
        Section {
            if note.type != .instruction {
                TextField("", text: Binding(get: { draft?.topic ?? "" }, set: { draft?.topic = $0 })).desktopInput(label: L10n.text("Topic"))
            }
            TextField("", text: Binding(get: { draft?.value ?? "" }, set: { draft?.value = $0 }), axis: .vertical)
                .lineLimit(3...10).desktopInput(.multiline, label: L10n.text("Content"))
            if note.source == nil {
                Toggle(L10n.text("Eligible for cloud approval"), isOn: Binding(get: { draft?.eligible == true }, set: { draft?.eligible = $0 })).toggleStyle(.switch)
            }
            HStack {
                Button(L10n.text("Cancel")) { if message != nil { dismiss() } else { draft = nil } }
                Button(L10n.text("Save")) {
                    var copy = note
                    copy.scope = scope
                    edit(.save(copy))
                }.buttonStyle(.desktopFlatProminent).disabled(note.value.trimmed.isEmpty)
            }
        } header: {
            DesktopSectionHeader(L10n.text("Review before saving"))
        }
    }

    private func reload() async {
        do {
            settings = try await workspace.authenticated().get(["context", "memory"])
            error = nil
        } catch { self.error = L10n.error(error.localizedDescription) }
    }

    private func edit(_ change: MemoryChange) {
        guard let settings else { return }
        Task {
            do {
                self.settings = try await workspace.authenticated().post(["context", "memory"], body: MemoryEdit(settings.revision, change))
                draft = nil
                error = nil
                if message != nil { dismiss() }
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }
}

struct ContextSettingsSheet: View {
    let workspace: Workspace
    let area: UUID?
    var project: UUID?
    var installationID: String? = nil
    private enum Section { case components, memory, checks }
    @ViewState private var section = Section.components
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack {
            Picker("", selection: $section) {
                Text(L10n.text("Components")).tag(Section.components)
                Text(L10n.text("Memory & Instructions")).tag(Section.memory)
                if project != nil { Text(L10n.text("Project checks")).tag(Section.checks) }
            }.pickerStyle(.segmented).desktopSelectionControl()
            if section == .checks, let project {
                ProjectFolderSettings(workspace: workspace, projectID: project)
            } else if section == .components {
                ComponentSettings(workspace: workspace, areaID: area, projectID: project, installationID: installationID)
            } else {
                MemorySettingsView(workspace: workspace, initial: project.map(ContextScope.project) ?? area.map(ContextScope.area) ?? .global)
            }
            Button(L10n.text("Done")) { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding().frame(width: 500, height: 490)
    }
}
