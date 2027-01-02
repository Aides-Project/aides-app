import AidesCore
import AppKit
import SwiftUI

/// A setup draft belongs to one authenticated workspace. Neither opening Aide
/// nor selecting a model creates a conversation or sends a message.
struct AideSetupPage: View {
    let workspace: Workspace
    let manageModels: (ChatModelSetup) -> Void
    var records: AideActions? = nil
    let created: (Chat) -> Void

    private struct Owner: Hashable {
        let id: UUID
        let session: ChatSession
    }

    // A transient outage retires the picker and its route. Keep only the
    // unsubmitted name, and only for the identical authenticated session.
    @ViewState private var draft: (owner: Owner, name: String)?

    // Next occupies the same place on both steps. A double click or a
    // Return held down in the picker must not confirm a permanent name.
    static func acceptsConfirmation(_ event: NSEvent?) -> Bool {
        guard let event else { return true }
        switch event.type {
        case .leftMouseUp: return event.clickCount <= 1
        case .keyDown: return !event.isARepeat
        default: return true
        }
    }

    private var unavailable: String {
        if ChatSession(workspace) == nil { return L10n.text("Not connected") }
        if workspace.currentWorkspaceID == nil { return L10n.text("Sync unavailable") }
        return L10n.text("Update the workspace host to set up Aide.", id: "aide.updateHost")
    }

    var body: some View {
        if let id = workspace.currentWorkspaceID, let session = ChatSession(workspace),
           workspace.state.supportsAide {
            let owner = Owner(id: id, session: session)
            let name = Binding<String>(get: {
                guard let draft, draft.owner == owner else { return AideSetup.defaultName }
                return draft.name
            }, set: { value in
                guard workspace.currentWorkspaceID == id, ChatSession(workspace) == session else { return }
                draft = (owner, value)
            })
            AideSetupSteps(workspace: workspace, workspaceID: id, session: session,
                           manageModels: manageModels, records: records, created: created, name: name)
                .onAppear { if draft?.owner != owner { draft = nil } }
                .id(owner)
        } else {
            WorkspacePageLayout(AideSetup.defaultName, id: "aide-setup-header") {
                records?.setupMenu
            } content: {
                Text(verbatim: unavailable)
                    .desktopUIFont(.body).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, WorkspacePageMetrics.horizontalInset)
            }
        }
    }
}

private struct AideSetupSteps: View {
    let workspace: Workspace
    let workspaceID: UUID
    let session: ChatSession
    let manageModels: (ChatModelSetup) -> Void
    var records: AideActions? = nil
    let created: (Chat) -> Void

    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var naming = false
    @ViewState private var route: ChatModelRoute?
    @Binding var name: String
    @ViewState private var issue: String?
    @ViewState private var creation: Task<Void, Never>?

    private var current: Bool {
        workspace.currentWorkspaceID == workspaceID && ChatSession(workspace) == session
            && workspace.state.supportsAide && workspace.state.aideChat == nil
    }

    private var validRoute: Bool { route?.available(in: workspace.state) == true }
    private var validName: Bool { AideSetup.validName(name) }
    private var canAdvance: Bool {
        current && creation == nil && !workspace.isWorking && validRoute && (!naming || validName)
    }
    private var composing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    var body: some View {
        WorkspacePageLayout(AideSetup.defaultName, id: "aide-setup-header") {
            records?.setupMenu
        } content: {
            ZStack {
                if naming {
                    nameStep.transition(transition(enteringFromEnd: true))
                } else {
                    ChatModelPicker(workspace: workspace, session: session, selection: $route, setup: manageModels)
                        .transition(transition(enteringFromEnd: false))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .disabled(creation != nil)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: naming)
        } footer: {
            controls
        }
        .onChange(of: validRoute) { _, valid in
            guard !valid, route != nil else { return }
            // A reconnect must never re-select a replacement route with the
            // same model ID. Leave the edited name intact for the next choice.
            route = nil
            issue = ChatModelProblem.changed.localizedDescription
        }
        .onChange(of: route) { _, selected in if selected != nil { issue = nil } }
        .onDisappear { creation?.cancel(); creation = nil }
    }

    private func transition(enteringFromEnd: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        let offset: CGFloat = (direction == .leftToRight) == enteringFromEnd ? 10 : -10
        let slide = AnyTransition.opacity.combined(with: .offset(x: offset, y: 0))
        // Keep the two sets of text legible at the crossover. The old
        // step clears before the new one fades in at the same location.
        return .asymmetric(insertion: slide.animation(.easeOut(duration: 0.11).delay(0.09)),
                           removal: slide.animation(.easeIn(duration: 0.09)))
    }

    private var nameStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                let title = L10n.text("Name")
                Text(verbatim: title).desktopUIFont(.body, weight: .medium)
                AideNameInput(name: $name, label: title, submit: advance)
                    .accessibilityIdentifier("aide-setup-name")
                    .accessibilityLabel(Text(verbatim: title))
                    .frame(maxWidth: .infinity)
                    .desktopInput(.name)
                Text(verbatim: L10n.text(
                    "You can’t change this name later. The selected model receives it in conversations that use chat context.",
                    id: "aide.nameHint"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                if !validName {
                    let limit = AideSetup.maximumNameLength.formatted(.number.locale(L10n.locale))
                    ModelSettingsError(message: L10n.text("Enter a valid name of up to \(limit) characters.",
                                                          id: "aide.invalidName"))
                }
            }
            .frame(maxWidth: 440, alignment: .leading)
            .padding(.horizontal, WorkspacePageMetrics.horizontalInset)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let issue { ModelSettingsError(message: issue) }
            HStack(spacing: 8) {
                if naming {
                    Button(L10n.text("Back", id: "aide.back")) { back() }
                        .buttonStyle(.desktopFlat)
                        .accessibilityIdentifier("aide-setup-back")
                        .focusable()
                        .onKeyPress(.return) { back(); return .handled }
                        .disabled(creation != nil)
                }
                Spacer(minLength: 0)
                if creation != nil { ProgressView().controlSize(.small) }
                Button(L10n.text("Next", id: "aide.next")) { advance() }
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("aide-setup-next")
                    .focusable()
                    .onKeyPress(.return) { advance(); return .handled }
                    .disabled(!canAdvance)
            }
        }
    }

    private func back() {
        guard naming, !composing, creation == nil else { return }
        naming = false
        if route != nil { issue = nil }
    }

    private func advance() {
        guard canAdvance, !composing, let route else { return }
        guard naming else { naming = true; return }
        guard AideSetupPage.acceptsConfirmation(NSApp.currentEvent) else { return }
        let request = AideSetup(workspaceID: workspaceID, expectedRoute: route, name: name.trimmed,
                                language: DesktopLocalization.shared.language.rawValue)
        issue = nil
        creation = Task { @MainActor in
            defer { if !Task.isCancelled { creation = nil } }
            guard !Task.isCancelled, current, route.available(in: workspace.state) else { return }
            do {
                let chat = try await workspace.createAide(request)
                guard !Task.isCancelled, workspace.currentWorkspaceID == workspaceID,
                      ChatSession(workspace) == session, workspace.state.aideChat?.id == chat.id else { return }
                created(chat)
            } catch {
                guard !Task.isCancelled, current else { return }
                issue = error.localizedDescription
            }
        }
    }
}

/// Focus once when this step enters the window. An update from a language,
/// connection or permission change must not select the text again.
private struct AideNameInput: NSViewRepresentable {
    @Binding var name: String
    let label: String
    let submit: () -> Void

    final class Field: NSTextField {
        private var requested = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !requested, let window else { return }
            requested = true
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, isEnabled, window.attachedSheet == nil,
                      (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
                      window.makeFirstResponder(self), let editor = currentEditor() as? NSTextView,
                      !editor.hasMarkedText() else { return }
                editor.setSelectedRange(.init(location: editor.string.utf16.count, length: 0))
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.delegate = context.coordinator
        field.drawsBackground = false
        field.isBordered = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityElement(true)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.input = self
        field.isEnabled = context.environment.isEnabled
        field.setAccessibilityRole(.textField)
        field.setAccessibilityIdentifier("aide-setup-name")
        field.setAccessibilityLabel(label)
        field.font = .systemFont(ofSize: context.environment.desktopTypography.pointSize(for: .body))
        field.textColor = NSColor(context.environment.desktopPalette.text.color)
        if field.currentEditor() == nil, field.stringValue != name { field.stringValue = name }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var input: AideNameInput

        init(_ input: AideNameInput) { self.input = input }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? Field,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            input.name = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText(), command == #selector(NSResponder.insertNewline(_:)) else { return false }
            input.submit()
            return true
        }
    }
}
