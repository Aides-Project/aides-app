import AidesCore
import SwiftUI

private extension HandoffNotice.Action {
    var optionTitle: String {
        switch self {
        case .markRead: L10n.text("Mark this email as read")
        case .pauseRule: L10n.text("Pause this rule")
        case .rename: L10n.text("Rename this file")
        case .shiftEvent: L10n.text("Move this event")
        }
    }
}

private extension AreaChange {
    var summary: String {
        switch self {
        case let .rename(name):
            L10n.text("New name: \(name)")
        case let .shiftEvent(minutes):
            minutes < 0
                ? L10n.text("Move \(minutes.magnitude) minutes earlier")
                : L10n.text("Move \(minutes) minutes later")
        case .markRead, .pauseRule: operation.optionTitle
        }
    }
}

private extension WorkspaceSource {
    func address(_ destination: AreaChangeDestination, from origin: UUID?, in state: AppState) -> String? {
        guard let location = WorkspaceSourceDetails(self, in: state).location else { return nil }
        switch destination {
        case .inbox:
            return L10n.text("Inbox in \(location)")
        case let .chat(id):
            let chats = WorkspaceLookup.destinations(for: self, from: origin, in: state)
            guard let item = chats.first(where: { $0.id == id }) else { return nil }
            return location + " / " + WorkspaceLookup.destinationTitle(item, in: chats)
        }
    }
}

struct ChatAreaChangeEditor: View {
    let workspace: Workspace
    let hit: WorkspaceSearchHit
    let target: ChatTurnTarget
    let options: ContextOptions
    let current: () -> Bool
    let close: () -> Void
    let cancel: () -> Void
    @ViewState private var selected = false
    @ViewState private var parameter = ""
    @ViewState private var destination: AreaChangeDestination?
    @ViewState private var failed = false

    private var action: AreaChange? {
        guard selected, let offer = hit.areaChangeAction else { return nil }
        let value: AreaChange
        switch offer {
        case .markRead: value = .markRead
        case .pauseRule: value = .pauseRule
        case .rename: value = .rename(name: parameter)
        case .shiftEvent:
            guard let minutes = Int(parameter.trimmed) else { return nil }
            value = .shiftEvent(minutes: minutes)
        }
        return value.valid(for: hit.source) ? value : nil
    }

    private var available: Bool {
        !failed && current() && workspace.offersChange(hit: hit, target: target, options: options)
    }

    private func address(_ item: AreaChangeDestination) -> String? {
        hit.source.address(item, from: target.area, in: workspace.state)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if available, let offer = hit.areaChangeAction {
                Text(verbatim: hit.title).desktopUIFont(.headline)
                WorkspaceSourceCaption(details: .init(hit.source, in: workspace.state), readOnly: false)
                Toggle(isOn: $selected) { Text(verbatim: offer.optionTitle) }
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("area-change-operation")
                    .onChange(of: selected) { _, active in
                        if !active { parameter = ""; destination = nil }
                    }
                if selected {
                    if offer == .rename {
                        TextField(L10n.text("New file name"), text: $parameter)
                            .accessibilityIdentifier("area-change-name")
                        if !parameter.isEmpty && action == nil {
                            Text(L10n.text("Enter a valid file name without a path."))
                                .foregroundStyle(DesktopWarning())
                        }
                    } else if offer == .shiftEvent {
                        TextField(L10n.text("Minutes"), text: $parameter)
                            .accessibilityIdentifier("area-change-minutes")
                        Text(L10n.text("Move 1–720 minutes. Enter -45 for 45 minutes earlier or 45 for 45 minutes later."))
                        if let action { Text(verbatim: action.summary).bold() }
                    }
                }
                Text(L10n.text("Send request to")).bold()
                destinationChoice(.inbox, id: "inbox")
                ForEach(WorkspaceLookup.destinations(for: hit.source, from: target.area, in: workspace.state)) { chat in
                    destinationChoice(.chat(chat.id), id: "chat-" + chat.id.uuidString)
                }
                if let destination, address(destination) == nil {
                    Text(L10n.text("Destination unavailable. Select again."))
                        .foregroundStyle(DesktopWarning())
                }
                Text(L10n.text("Adding to the draft won’t send anything. The receiving Area must approve the change separately."))
                    .foregroundStyle(DesktopSecondary())
                Button(L10n.text("Add to draft")) {
                    guard available, let action, let destination, address(destination) != nil,
                          workspace.stageAreaChange(hit: hit, action: action, destination: destination,
                                                    target: target, options: options) else { failed = true; return }
                    close()
                }
                .disabled(workspace.isWorking || action == nil || destination.flatMap(address) == nil)
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("area-change-stage")
            } else {
                Text(L10n.text("The offer changed. Return to search and choose again.")).foregroundStyle(DesktopWarning())
            }
            Button(L10n.text("Cancel"), action: cancel)
                .buttonStyle(.desktopFlat).accessibilityIdentifier("area-change-cancel")
        }.desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func destinationChoice(_ item: AreaChangeDestination, id: String) -> some View {
        if let title = address(item) {
            Button { destination = item } label: {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: destination == item ? "checkmark.circle.fill" : "circle")
                    Text(verbatim: title).multilineTextAlignment(.leading)
                }
            }.buttonStyle(.desktopFlat)
                .accessibilityAddTraits(destination == item ? [.isSelected] : [])
                .accessibilityIdentifier("area-change-" + id)
        }
    }
}

struct ChatAreaChangeBar: View {
    let workspace: Workspace
    let chat: Chat
    let target: ChatTurnTarget?
    let options: ContextOptions?

    var body: some View {
        let selection = workspace.turnSelections[chat.id]
        let token = workspace.changeDraftIDs[chat.id]
        VStack(alignment: .leading, spacing: 4) {
            if let draft = workspace.currentChange(in: chat.id), draft.target.sameReview(as: target),
               let options, let selection, draft.target.accepts(selection, in: options),
               let source = selection.changeSource, let action = selection.areaChange,
               let title = source.address(selection.handoffChatID.map(AreaChangeDestination.chat) ?? .inbox,
                                          from: target?.area, in: workspace.state) {
                Text(verbatim: draft.title).bold()
                Text(verbatim: action.summary)
                Text(verbatim: L10n.text("Request to \(title)"))
                Text(L10n.text("Requires separate approval in the receiving Area."))
                    .foregroundStyle(DesktopSecondary())
            } else {
                Text(verbatim: WorkspaceLookup.unavailableRequest).foregroundStyle(DesktopWarning())
            }
            Button(L10n.text("Remove change request")) {
                guard token == workspace.changeDraftIDs[chat.id],
                      ChatReviewBaseline(selection).matches(workspace.turnSelections[chat.id]) else { return }
                workspace.removeChange(in: chat.id)
            }.accessibilityIdentifier("workspace-remove-change-request")
        }.desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
    }
}
