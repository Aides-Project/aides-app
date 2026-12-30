import AidesCore
import SwiftUI

private extension HandoffNotice.Action {
    var optionTitle: String {
        switch self {
        case .markRead: ccText("Mark this email as read", "将这封邮件标为已读")
        case .pauseRule: ccText("Pause this rule", "暂停这条规则")
        case .rename: ccText("Rename this file", "重命名此文件")
        case .shiftEvent: ccText("Move this event", "移动此日程")
        }
    }
}

private extension AreaChange {
    var summary: String {
        switch self {
        case let .rename(name):
            ccText("New name: \(name)", "新名称为「\(name)」")
        case let .shiftEvent(minutes):
            minutes < 0
                ? ccText("Move \(minutes.magnitude) minutes earlier", "提前 \(minutes.magnitude) 分钟")
                : ccText("Move \(minutes) minutes later", "延后 \(minutes) 分钟")
        case .markRead, .pauseRule: operation.optionTitle
        }
    }
}

private extension WorkspaceSource {
    func address(_ destination: AreaChangeDestination, from origin: UUID?, in state: AppState) -> String? {
        guard let location = WorkspaceSourceDetails(self, in: state).location else { return nil }
        switch destination {
        case .inbox:
            return ccText("Inbox in \(location)", "\(location) 的收件箱")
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
                        TextField(ccText("New file name", "新文件名"), text: $parameter)
                            .accessibilityIdentifier("area-change-name")
                        if !parameter.isEmpty && action == nil {
                            Text(ccText("Enter a valid file name without a path.", "请输入有效的文件名，不含路径。"))
                                .foregroundStyle(DesktopWarning())
                        }
                    } else if offer == .shiftEvent {
                        TextField(ccText("Minutes", "分钟数"), text: $parameter)
                            .accessibilityIdentifier("area-change-minutes")
                        Text(ccText("Move 1–720 minutes. Enter -45 for 45 minutes earlier or 45 for 45 minutes later.",
                                    "可提前或延后 1–720 分钟。提前 45 分钟填 -45，延后 45 分钟填 45。"))
                        if let action { Text(verbatim: action.summary).bold() }
                    }
                }
                Text(ccText("Send request to", "更改请求送往")).bold()
                destinationChoice(.inbox, id: "inbox")
                ForEach(WorkspaceLookup.destinations(for: hit.source, from: target.area, in: workspace.state)) { chat in
                    destinationChoice(.chat(chat.id), id: "chat-" + chat.id.uuidString)
                }
                if let destination, address(destination) == nil {
                    Text(ccText("Destination unavailable. Select again.", "收件处已失效，请重新选择。"))
                        .foregroundStyle(DesktopWarning())
                }
                Text(ccText("Adding to the draft won’t send anything. The receiving Area must approve the change separately.",
                            "加入草稿不会发送。发送后，需在目标领域另行审批。"))
                    .foregroundStyle(DesktopSecondary())
                Button(ccText("Add to draft", "加入草稿")) {
                    guard available, let action, let destination, address(destination) != nil,
                          workspace.stageAreaChange(hit: hit, action: action, destination: destination,
                                                    target: target, options: options) else { failed = true; return }
                    close()
                }
                .disabled(workspace.isWorking || action == nil || destination.flatMap(address) == nil)
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("area-change-stage")
            } else {
                Text(ccText("The offer changed. Return to search and choose again.",
                            "可用操作已变化，请返回搜索并重新选择。")).foregroundStyle(DesktopWarning())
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
                Text(verbatim: ccText("Request to \(title)", "请求送往 \(title)"))
                Text(ccText("Requires separate approval in the receiving Area.", "发送后，仍需在目标领域另行审批。"))
                    .foregroundStyle(DesktopSecondary())
            } else {
                Text(verbatim: WorkspaceLookup.unavailableRequest).foregroundStyle(DesktopWarning())
            }
            Button(ccText("Remove change request", "移除更改请求")) {
                guard token == workspace.changeDraftIDs[chat.id],
                      ChatReviewBaseline(selection).matches(workspace.turnSelections[chat.id]) else { return }
                workspace.removeChange(in: chat.id)
            }.accessibilityIdentifier("workspace-remove-change-request")
        }.desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
    }
}
