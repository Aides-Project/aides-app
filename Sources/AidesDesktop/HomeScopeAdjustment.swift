import AidesCore
import SwiftUI

extension HomeScopeCorrection {
    func wideningNotice(for edit: Edit) -> String? {
        let anyOrigin = edit.origin == .unrestricted
        let anyTarget = edit.target == .unrestricted
        guard anyOrigin && initial.origin != .unrestricted || anyTarget && initial.target != .unrestricted else { return nil }
        if anyOrigin && anyTarget { return L10n.text("This searches all origin and target devices.") }
        if anyOrigin { return L10n.text("This includes tasks started on any device.") }
        return L10n.text("This includes tasks sent to any device.")
    }

    fileprivate var filters: String {
        let labels = statuses.map { status in
            switch status {
            case .queued: L10n.text("Queued")
            case .scheduled: L10n.text("Scheduled")
            case .running: L10n.text("Running")
            case .waitingApproval: L10n.text("Waiting for approval")
            case .waiting: L10n.text("Waiting")
            case .completed: L10n.text("Completed")
            case .failed: L10n.text("Failed")
            case .cancelled: L10n.text("Cancelled")
            }
        }
        return ([title?.trimmed].compactMap { $0 }.filter { !$0.isEmpty } + labels).joined(separator: " · ")
    }
}

struct HomeScopeAdjustment: View {
    typealias Choice = HomeScopeCorrection.Choice
    typealias Edit = HomeScopeCorrection.Edit

    let workspace: Workspace
    @Bindable var reading: HomeAgentReading
    let workspaceID: UUID
    let conversationID: UUID
    let scope: HomeScopeCorrection
    @FocusState.Binding var toggleFocused: Bool
    let submit: (Edit) -> Void
    @Environment(\.desktopPalette) private var palette

    private var selection: Edit? {
        guard let edit = reading.scopeEdit, edit.turn == scope.initial.turn,
              edit.revision == scope.initial.revision else { return nil }
        return edit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                guard current else { return }
                reading.scopeEdit = selection == nil ? scope.initial : nil
            } label: {
                Label(L10n.text("Adjust scope"), systemImage: selection == nil ? "chevron.right" : "chevron.down")
                    .desktopUIFont(.body, weight: .medium)
            }
            .desktopLink()
            .focused($toggleFocused)
            .accessibilityValue(selection == nil ? L10n.text("Collapsed") : L10n.text("Expanded"))
            .accessibilityIdentifier("home-agent-adjust-scope")
            if let edit = selection {
                Text(verbatim: scope.filters)
                    .desktopUIFont(.callout, weight: .medium)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(L10n.text("Unchanged filters, \(scope.filters)"))
                DesktopPicker(L10n.text("Origin device"), selection: field(\.origin), options: options,
                              placeholder: L10n.text("Pending"))
                    .accessibilityIdentifier("home-agent-scope-origin")
                DesktopPicker(L10n.text("Target device"), selection: field(\.target), options: options,
                              placeholder: L10n.text("Pending"))
                    .accessibilityIdentifier("home-agent-scope-target")
                if let notice = scope.wideningNotice(for: edit) {
                    Text(verbatim: notice)
                        .desktopUIFont(.callout)
                        .foregroundStyle(palette.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("home-agent-scope-notice")
                }
                Button(L10n.text("Search again")) { submit(edit) }
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(!workspace.home.canRequery(edit, conversationID: conversationID, workspaceID: workspaceID))
                    .accessibilityHint(L10n.text("Searches with these devices and keeps your draft."))
                    .accessibilityIdentifier("home-agent-requery")
            }
        }
        .disabled(reading.sending)
        .onChange(of: selection) { _, next in
            if next != nil { reading.scroll.wrappedValue.scrollTo(edge: .bottom) }
        }
    }

    private var current: Bool {
        guard !reading.sending, !workspace.home.isRechecking,
              let snapshot = workspace.home.snapshot, snapshot.workspaceID == workspaceID,
              reading.target.conversation == conversationID else { return false }
        return reading.scopeCorrection(in: snapshot) == scope
    }

    private var options: [DesktopOption<Choice>] {
        [DesktopOption<Choice>(.unrestricted, L10n.text("Any"))] +
            scope.devices.map { DesktopOption<Choice>(.device($0.id), $0.name) }
    }

    private func field(_ key: WritableKeyPath<Edit, Choice>) -> Binding<Choice> {
        Binding {
            (selection ?? scope.initial)[keyPath: key]
        } set: { value in
            guard current, var edit = selection else { return }
            edit[keyPath: key] = value
            reading.scopeEdit = edit
        }
    }
}
