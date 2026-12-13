import AidesCore
import SwiftUI

struct ChatContextPicker: View {
    let workspace: Workspace
    let chat: Chat
    let model: ModelProfile
    var reference: Message?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var options: ContextOptions?
    @ViewState private var selection = TurnSelection(revision: 0)
    @ViewState private var error: String?
    @ViewState private var fromChat: UUID?
    @ViewState private var preference = ""
    @ViewState private var expanded = Set<UUID>()
    @ViewState private var previews = [UUID: String]()

    var body: some View {
        VStack(alignment: .leading) {
            Text(L10n.text("Context for next message")).font(.headline)
            Text(model.name + " · " + model.kind.rawValue).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.orange) }
            if let options {
                Form {
                    if !model.kind.isLocal {
                        Section(L10n.text("Cloud approval")) {
                            Text(L10n.text("Only selected sources may be sent with this message. Expand a source to review it."))
                            Toggle(L10n.text("Allow up to 3 additional lookup requests"), isOn: $selection.lookup)
                            if !preference.isEmpty {
                                Toggle(preference, isOn: Binding(get: { selection.approvePreference == true },
                                                                 set: { selection.approvePreference = $0 }))
                            }
                        }
                    }
                    Section(L10n.text("Skills and references")) {
                        ForEach(options.items) { item in
                            VStack(alignment: .leading) {
                                if model.kind.isLocal && (item.kind == .memory || item.kind == .instruction) {
                                    Text(item.displayTitle)
                                } else {
                                    Toggle(item.displayTitle, isOn: chosen(item))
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
                                            }
                                        }))
                                }
                                if !item.eligible && !model.kind.isLocal { Text(L10n.text("Local only")).font(.caption) }
                                if !item.preview.isEmpty { Text(item.preview).font(.caption).foregroundStyle(.secondary) }
                                Button {
                                    togglePreview(item)
                                } label: {
                                    Label(expanded.contains(item.id) ? L10n.text("Hide content") : L10n.text("Review content"),
                                          systemImage: expanded.contains(item.id) ? "chevron.down" : "chevron.right")
                                        .font(.callout)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("preview-" + item.id.uuidString)
                                if expanded.contains(item.id) {
                                    if let text = previews[item.id] {
                                        Text(text).textSelection(.enabled).font(.callout)
                                    } else { ProgressView() }
                                }
                            }
                        }
                        if options.items.isEmpty { Text(L10n.text("No additional sources available.")) }
                    }
                    if model.kind.isLocal {
                        Section(L10n.text("Reference one message")) {
                            Picker(L10n.text("Chat"), selection: $fromChat) {
                                Text(L10n.text("None")).tag(UUID?.none)
                                ForEach(workspace.state.chats) { Text(chatTitle($0)).tag(Optional($0.id)) }
                            }.onChange(of: fromChat) { old, _ in if old != nil { selection.reference = nil } }
                            if let source = workspace.state.chats.first(where: { $0.id == fromChat }) {
                                Picker(L10n.text("Message"), selection: $selection.reference) {
                                    Text(L10n.text("None")).tag(UUID?.none)
                                    ForEach(source.messages.filter { $0.role != .system }) {
                                        Text(String($0.text.prefix(60))).tag(Optional($0.id))
                                    }
                                }
                                if let message = source.messages.first(where: { $0.id == selection.reference }) {
                                    Text(message.text).textSelection(.enabled)
                                    Text(L10n.text("The reply will be saved in the current chat. Access is limited to this turn."))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }.formStyle(.grouped)
            } else { Spacer() }
            HStack {
                Button(L10n.text("Clear")) { workspace.turnSelections[chat.id] = nil; dismiss() }
                Spacer()
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Use once")) {
                    workspace.turnSelections[chat.id] = selection
                    dismiss()
                }.disabled(options == nil).buttonStyle(.desktopFlatProminent)
            }
        }
        .padding().frame(width: 500, height: 490)
        .task {
            do {
                let payload: ContextOptions = try await workspace.authenticated().post(["context","options"], body: OptionsRequest(chat))
                let connection = workspace.state.cloudConnection(for: model)
                if let old = workspace.turnSelections[chat.id], old.revision == payload.revision, old.modelID == model.id,
                   old.connectionID == connection?.id, old.credentialRevision == connection?.credentialRevision,
                   old.preferenceRevision == workspace.state.settings.preferenceRevision { selection = old }
                selection.modelID = model.id
                selection.revision = payload.revision
                selection.connectionID = connection?.id
                selection.credentialRevision = connection?.credentialRevision
                selection.preferenceRevision = workspace.state.settings.preferenceRevision
                preference = workspace.state.settings.preference
                if let reference { selection.reference = reference.id }
                fromChat = workspace.state.chats.first { source in source.messages.contains { $0.id == selection.reference } }?.id
                options = payload
            } catch { self.error = L10n.error(error.localizedDescription) }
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
            selection.approved.removeAll { $0 == item.id }
            selection.documents.removeAll { $0 == item.id }
            if on {
                selection.approved.append(item.id)
                if item.kind == .reference && model.kind.isLocal { selection.documents.append(item.id) }
            }
        })
    }
}

struct UsedContext: View {
    let workspace: Workspace
    let messageID: UUID
    @ViewState private var trace: ContextTrace?
    @ViewState private var evidence: String?

    var body: some View {
        Group {
            if let trace, !trace.sources.isEmpty || !trace.omissions.isEmpty || trace.calls > 1 || trace.attachmentLabels?.isEmpty == false {
                DisclosureGroup(L10n.text("Context used")) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(trace.attachmentLabels ?? [], id: \.self) { Text($0) }
                        ForEach(trace.sources.filter { $0.kind != .progress }) { source in
                            Button("[\(source.id)] " + source.label) {
                                Task {
                                    do {
                                        let result: ContextEvidence = try await workspace.authenticated()
                                            .get(["context","source",messageID.uuidString,source.id])
                                        evidence = result.text
                                    } catch { evidence = L10n.text("This source is no longer available.") }
                                }
                            }.buttonStyle(.link)
                        }
                        ForEach(Array(trace.omissions.enumerated()), id: \.offset) { Text(L10n.lookup($0.element)) }
                        if let evidence {
                            Text(evidence).textSelection(.enabled)
                            Button(L10n.text("Close")) { self.evidence = nil }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.font(.callout).foregroundStyle(.secondary)
            } else { Color.clear.frame(height: 0) }
        }
        .task(id: messageID) {
            guard !workspace.isPreview else { return }
            trace = try? await workspace.authenticated().get(["context","trace",messageID.uuidString])
        }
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
