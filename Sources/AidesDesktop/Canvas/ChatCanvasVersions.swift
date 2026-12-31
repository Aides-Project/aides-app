import AidesCore
import SwiftUI

struct ChatCanvasVersions: View {
    let context: ChatBlockContext
    let document: CanvasDocument
    let state: ComponentJSON
    @ViewState private var presented = false

    var body: some View {
        let version = "v\(context.block.artifact?.revision ?? 1)"
        if document.isIndependentExample {
            Button {
                presented = true
            } label: {
                Text(verbatim: L10n.text("Versions") + "  " + version)
            }
            .help(L10n.text("Edit and manage canvas versions"))
            .accessibilityLabel(L10n.text("Canvas versions"))
            .accessibilityValue(version)
            .accessibilityIdentifier("canvas-versions")
            .disabled(!context.isCurrent || context.chat.archivedAt != nil)
            .sheet(isPresented: $presented) {
                CanvasVersionSheet(context: context, document: document, liveState: state)
            }
        } else {
            Text(verbatim: L10n.text("Read-only snapshot \(version)"))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .help(L10n.text("You can’t edit this snapshot or replace its data."))
                .accessibilityIdentifier("canvas-snapshot-version")
        }
    }
}

private struct CanvasVersionSheet: View {
    let context: ChatBlockContext
    let document: CanvasDocument
    let liveState: ComponentJSON
    @Environment(\.dismiss) private var dismiss
    @ViewState private var revision: Int?
    @ViewState private var original: ArtifactAccess?
    @ViewState private var comparedVersion: Int?
    @ViewState private var loaded: CanvasDocument?
    @ViewState private var comparison: CanvasDocument?
    @ViewState private var parent: ArtifactAccess?
    @ViewState private var name = ""
    @ViewState private var question = ""
    @ViewState private var chosen = Set<String>()
    @ViewState private var failure: String?
    @ViewState private var retryID = 0

    private struct LoadKey: Equatable {
        let source: ArtifactAccess?
        let retry: Int
    }
    @ViewState private var needsVerification = false
    @ViewState private var pending: Task<Void, Never>?
    @ViewState private var inspectSource = false
    @ViewState private var departure: Departure?
    @ViewState private var dirty = false
    @ViewState private var blocked = false

    private enum Departure: Equatable {
        case close
        case version(Int)
        case original(ArtifactAccess)
    }

    private var hasDraft: Bool {
        guard let loaded else { return false }
        return name != loaded.work.title || !question.isEmpty || !chosen.isEmpty
    }

    private func leave(_ target: Departure, discard: Bool = false) {
        guard pending == nil, context.isCurrent else { return }
        guard !hasDraft || discard else { departure = target; return }
        departure = nil
        switch target {
        case .close:
            dismiss()
            return
        case .version(let value):
            guard history.contains(where: { $0.reference.revision == value }) else { return }
            revision = value
        case .original(let value):
            guard value == originalHead else { return }
            original = value
            revision = value.reference.revision
        }
        loaded = nil
        question = ""
        chosen = []
        name = ""
    }

    private var workspace: Workspace { context.workspace }
    private var history: [ArtifactAccess] { ChatCanvasRevision.history(context: context, original: original) }
    private var number: Int { revision ?? context.block.artifact?.revision ?? 1 }
    private var source: ArtifactAccess? { history.first { $0.reference.revision == number } }
    private var latest: ArtifactAccess? { history.first }
    private var originalHead: ArtifactAccess? {
        guard let parent else { return nil }
        return ChatCanvasRevision.history(context: context, original: parent).first
    }
    private var model: ModelProfile? { workspace.state.chatModels.first { $0.id == context.chat.modelID } }
    private var target: ChatTurnTarget? {
        guard let value = ChatTurnTarget(workspace, chat: context.chat, model: model),
              workspace.chatRoutesSeen[context.chat.id] == value.route else { return nil }
        return value
    }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validName: Bool { (1...256).contains(trimmed.utf8.count) }
    private var request: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ReadingHeader(title: L10n.text("Canvas versions"), symbol: "clock.arrow.circlepath",
                          identifier: "canvas-versions", busy: pending != nil) { leave(.close) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: loaded?.work.title ?? document.work.title).desktopUIFont(.headline)
                    if !history.isEmpty { versionPicker.disabled(needsVerification) }
                    if source == nil {
                        Text(L10n.text("This version is missing from chat history. Open the latest canvas in the chat."))
                            .foregroundStyle(DesktopWarning())
                    } else if let loaded, let source, context.isCurrent {
                        controls(loaded, source: source)
                    } else if failure == nil {
                        ProgressView(L10n.text("Loading canvas preview…")).controlSize(.small)
                    } else {
                        Button(L10n.text("Retry loading")) { retryID += 1 }
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(3)
                .disabled(pending != nil)
            }
            if let failure {
                Text(verbatim: failure).foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                if needsVerification {
                    Button(L10n.text("Return to chat to verify")) { leave(.close) }
                }
            }
        }
        .padding(16)
        .desktopUIFont(.body)
        .privacySensitive()
        .managementSheetSize()
        .preference(key: SettingsDraftKey.self, value: hasDraft)
        .preference(key: SettingsBusyKey.self, value: pending != nil)
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $departure) {
            leave($0, discard: true)
        }
        .interactiveDismissDisabled(pending != nil || departure != nil)
        .modalBackdropDismiss(disabled: pending != nil || departure != nil) { leave(.close) }
        .task(id: LoadKey(source: source, retry: retryID)) { await load() }
        .onChange(of: context.isCurrent) {
            if !context.isCurrent { dismiss() }
        }
        .onDisappear { pending?.cancel() }
    }

    @ViewBuilder private var versionPicker: some View {
        DesktopPicker(L10n.text("Version to edit"), selection: Binding(get: { number }, set: {
            if $0 != number { leave(.version($0)) }
        }), options: history.map { item in
            let suffix = item == latest ? L10n.text(" (Latest)") : ""
            return DesktopOption(item.reference.revision, "v\(item.reference.revision)" + suffix)
        })
        if let latest, latest.reference.revision != number {
            Text(L10n.text("A newer revision exists. Edit the latest, restore this version, or save a separate copy."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
    }

    @ViewBuilder private func controls(_ current: CanvasDocument, source: ArtifactAccess) -> some View {
        Text(verbatim: current.work.summary).desktopContentFont()
        if let comparison {
            DisclosureGroup(L10n.text("Compare v\(comparedVersion ?? 1) → v\(number)")) {
                VStack(alignment: .leading, spacing: 6) {
                    let difference = CanvasComparison.between(comparison, current)
                    Text(verbatim: comparison.work.title + " → " + current.work.title)
                    Text(verbatim: comparison.work.summary + " → " + current.work.summary)
                    ForEach(difference, id: \.self) { row in Text(verbatim: row) }
                }.frame(maxWidth: .infinity, alignment: .leading).desktopUIFont(.callout)
            }
        }
        DesktopEditableField(L10n.text("Canvas name"), text: $name)
        if !validName {
            Text(L10n.text("Enter a name up to 256 UTF-8 bytes."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
        let values = source.reference == context.block.artifact ? liveState : current.savedState ?? current.work.initialState
        let controls = current.work.controls.filter { $0.kind != .button }
        if !controls.isEmpty {
            Text(L10n.text("Include these current values when saving or asking for changes"))
                .desktopUIFont(.callout, weight: .medium)
            ForEach(controls) { control in
                Toggle(isOn: Binding(get: { chosen.contains(control.id) }, set: { on in
                    if on { chosen.insert(control.id) } else { chosen.remove(control.id) }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: control.label)
                        Text(verbatim: CanvasComparison.value(values[control.id]))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    .accessibilityElement(children: .combine)
                }
                .toggleStyle(.checkbox)
            }
        }
        let parameters = (values.objectValue ?? [:]).filter { chosen.contains($0.key) }
        Text(L10n.text("Saving runs a safety check in the isolated player and adds a new message. Restore uses the exact saved version."))
            .foregroundStyle(DesktopSecondary()).desktopUIFont(.callout)
        Text(verbatim: workspace.workspaceHostLabel).desktopUIFont(.callout)
        saveButtons(source: source, parameters: parameters)
            .disabled(needsVerification)
        Divider()
        editForm(current, source: source, parameters: parameters)
    }

    @ViewBuilder private func saveButtons(source: ArtifactAccess, parameters: [String: ComponentJSON]) -> some View {
        if let parent, latest == source {
            if let originalHead, originalHead != parent {
                Text(L10n.text("The original changed after you requested this draft. Start again from the latest version or save the draft separately."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                Button(L10n.text("Edit latest original")) {
                    leave(.original(originalHead))
                }.accessibilityIdentifier("canvas-rebase")
            } else {
                Button(L10n.text("Test and apply to original v\(parent.reference.revision)")) {
                    save(.adopt, source: source, base: parent, parameters: parameters)
                }.disabled(!validName).buttonStyle(.desktopFlatProminent).accessibilityIdentifier("canvas-adopt")
            }
        }
        SettingsActions { actions(source, parameters: parameters) }
    }

    @ViewBuilder private func actions(_ source: ArtifactAccess, parameters: [String: ComponentJSON]) -> some View {
        if source == latest {
            Button(L10n.text("Save new version")) {
                save(.save, source: source, base: source, parameters: parameters)
            }.disabled(!validName).accessibilityIdentifier("canvas-save")
        } else if let latest {
            Button(L10n.text("Restore as a new version")) {
                save(.restore, source: source, base: latest, parameters: [:])
            }.accessibilityIdentifier("canvas-restore")
        }
        Button(L10n.text("Save a copy", id: "chatCanvasVersions.saveACopy")) {
            save(.branch, source: source, base: nil, parameters: parameters)
        }.disabled(!validName).accessibilityIdentifier("canvas-branch")
    }

    @ViewBuilder private func editForm(_ current: CanvasDocument, source: ArtifactAccess,
                                       parameters: [String: ComponentJSON]) -> some View {
        Text(L10n.text("Ask for changes")).desktopUIFont(.headline)
        if let target, let model {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: model.localPickerName)
                Text(verbatim: workspace.state.billingLabel(for: model))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            .accessibilityElement(children: .combine)
            Text(L10n.text("Send this version’s complete source, checked values and request to this model once. Preview the draft before applying it."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            DisclosureGroup(L10n.text("Review source"), isExpanded: $inspectSource) {
                if inspectSource {
                    let encoder = JSONEncoder()
                    let data = try? encoder.encode(current.work)
                    Text(verbatim: String(decoding: data ?? Data(), as: UTF8.self))
                        .desktopCodeFont().textSelection(.enabled)
                }
            }
            TextField(L10n.text("Describe the change"), text: $question, axis: .vertical)
                .lineLimit(2...6).desktopInput(.multiline)
                .accessibilityIdentifier("canvas-follow-up")
            Button(model.kind.isLocal ? L10n.text("Send to local model") :
                       L10n.text("Allow once and send to cloud")) {
                perform {
                    try await ChatCanvasRevision.ask(request, source: source, parameters: parameters,
                                                      target: target, context: context)
                }
            }
            .disabled(needsVerification || request.isEmpty || request.count > 20_000 || workspace.isWorking ||
                      workspace.state.tasks.contains { $0.chatID == context.chat.id && $0.isPendingReply })
            .accessibilityIdentifier("canvas-request-edit")
            if request.count > 20_000 {
                Text(L10n.text("Shorten the request to 20,000 characters."))
                    .foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
            }
        } else {
            Text(L10n.text("Choose a model in this chat to request changes."))
        }
    }

    private func load() async {
        guard document.isIndependentExample, let source else { return }
        failure = nil
        loaded = nil
        comparison = nil
        parent = nil
        inspectSource = false
        chosen = []
        do {
            let item = try await ChatCanvasRevision.read(source, context: context)
            let original = try await ChatCanvasRevision.origin(source, context: context)
            let other = original ?? history.first(where: { $0 != source })
            let previous: CanvasDocument?
            if let other { previous = try await ChatCanvasRevision.read(other, context: context) }
            else { previous = nil }
            try Task.checkCancellation()
            guard context.isCurrent, source == self.source else { return }
            parent = original
            comparedVersion = other?.reference.revision
            comparison = previous
            name = item.work.title
            loaded = item
        } catch {
            if !Task.isCancelled { failure = L10n.text("This version is unavailable.") }
        }
    }

    private func save(_ action: CanvasRevisionRequest.Action, source: ArtifactAccess,
                      base: ArtifactAccess?, parameters: [String: ComponentJSON]) {
        perform {
            _ = try await ChatCanvasRevision.write(action, workspace: workspace, chat: context.chat,
                                                    source: source, base: base, name: action == .restore ? nil : trimmed,
                                                    parameters: parameters)
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard pending == nil, departure == nil, !needsVerification, context.isCurrent else { return }
        failure = nil
        pending = Task {
            defer { pending = nil }
            do {
                try Task.checkCancellation()
                guard context.isCurrent else { return }
                try await operation()
                dismiss()
            } catch {
                if Task.isCancelled || !context.isCurrent { return }
                switch CanvasWriteIssue(error) {
                case .conflict:
                    failure = L10n.text("Version conflict. Open the latest original to edit again, or save a copy.")
                case .declined:
                    failure = L10n.text("The host declined the request. Check access and version history before retrying.")
                case .unknown:
                    needsVerification = true
                    failure = L10n.text("Result unconfirmed. Check for a new message or version in this chat before submitting again.")
                }
            }
        }
    }
}
