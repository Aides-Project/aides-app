import AidesCore
import SwiftUI

/// Keep the same name in the picker and in review. Only ambiguous destinations need a code.
enum HandoffDestinationLabel {
    static func display(_ name: String, id: String, choices: [(id: String, name: String)]) -> String {
        let matches = choices.filter { $0.name == name && $0.id != id }
        guard !matches.isEmpty else { return name }
        let short = id.prefix(8)
        let code = matches.contains { $0.id.prefix(8) == short } ? id : String(short)
        return name + " (\(code))"
    }
}

struct CalendarReminderHandoff: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let selection: CalendarReminderSelection
    @ViewState private var delivery: CalendarReminderDelivery?
    @ViewState private var submitted = false

    var body: some View {
        let targets = client.calendarReminderTargets(from: binding)
        Group {
            if submitted {
                Text(L10n.text("Check the calendar before copying this event again."))
                    .desktopUIFont(.caption).foregroundStyle(ReviewSecondary())
            } else if !targets.isEmpty {
                DesktopActionMenu {
                    ForEach(targets) { target in
                        Button { choose(target) } label: {
                            Text(verbatim: destination(target, choices: targets))
                        }
                    }
                } label: {
                    Label(L10n.text("Copy event title to Reminders…"), systemImage: "checklist")
                }
                .accessibilityIdentifier("calendar-reminder-handoff")
            }
        }
        .sheet(item: $delivery) { item in
            CalendarReminderSheet(workspace: workspace, delivery: item,
                source: label(item.target.sourceLink, item.target.sourceDevice),
                destination: destination(item.target, choices: targets))
                .onDisappear { if item.submitted { submitted = true } }
        }
        .onChange(of: selection) {
            delivery?.close()
            delivery = nil
            submitted = false
        }
        .onDisappear { delivery?.close() }
    }

    private func label(_ link: ComponentJSON, _ device: UUID) -> String {
        [link["apple"]?.text("label") ?? "", workspace.deviceLabel(device)]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func destination(_ target: CalendarReminderTarget, choices: [CalendarReminderTarget]) -> String {
        HandoffDestinationLabel.display(label(target.link, target.device), id: target.id,
            choices: choices.map { ($0.id, label($0.link, $0.device)) })
    }

    private func choose(_ target: CalendarReminderTarget) {
        guard !submitted, delivery == nil, let session = ChatSession(workspace) else { return }
        delivery = CalendarReminderDelivery(target, selection: selection, client: client) { [workspace] in
            ChatSession(workspace) == session && workspace.currentWorkspaceID == target.workspace &&
                workspace.state.devices.contains { $0.id == target.sourceDevice } &&
                workspace.state.devices.contains { $0.id == target.device }
        }
    }
}

struct CalendarReminderSheet: View {
    let workspace: Workspace
    let delivery: CalendarReminderDelivery
    let source: String
    let destination: String
    @Environment(\.dismiss) private var dismiss
    @ViewState private var task: Task<Void, Never>?

    var body: some View {
        VStack {
            if delivery.current, let pending = delivery.waiting {
                ComponentApprovalSheet(source: destination, summary: pending.text("summary"), detail: pending["review"],
                    devices: DecisionDevices(pending).labels(in: workspace, reviewing: true)) { choice in
                        task = Task { await delivery.decide(pending, allow: choice == true) }
                    }
                    .disabled(delivery.busy)
                    .task { await delivery.pickup(pending) }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Text(L10n.text("Copy event title to Reminders")).desktopUIFont(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if delivery.current {
                                ReviewField(title: L10n.text("Source"), value: source)
                                ReviewField(title: L10n.text("Destination"), value: destination)
                                Text(verbatim: delivery.selection.title).desktopContentFont()
                                ReviewField(title: L10n.text("Starts at"), value: delivery.selection.start)
                                if let message = delivery.message {
                                    if delivery.saved {
                                        Label(message, systemImage: "checkmark.circle")
                                    } else {
                                        Text(verbatim: message).foregroundStyle(DesktopWarning())
                                    }
                                } else {
                                    Text(L10n.text("Only the title will be copied. The reminder will have no date, repeat or alert. Calendar will keep its existing alerts. People sharing the list may see the title."))
                                        .desktopUIFont(.callout)
                                }
                            } else {
                                Text(L10n.text("Access changed. Check the result and select the event again."))
                                    .foregroundStyle(DesktopWarning())
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    SettingsActions(alignment: .trailing) {
                        Button(L10n.text("Close")) { dismiss() }
                            .keyboardShortcut(.cancelAction).buttonStyle(.desktopFlat).disabled(delivery.busy)
                        if delivery.busy {
                            ProgressView().controlSize(.small)
                        } else if delivery.current, !delivery.submitted, delivery.message == nil {
                            Button(L10n.text("Review reminder")) {
                                task = Task { await delivery.review() }
                            }.buttonStyle(.desktopFlatProminent).accessibilityIdentifier("calendar-review-reminder")
                        }
                    }
                }
                .padding(18)
                .reviewSheetSize()
            }
        }
        .interactiveDismissDisabled()
        .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                              disabled: delivery.busy || (delivery.current && delivery.waiting != nil))
        .desktopUIFont(.body)
        .privacySensitive()
        .onDisappear {
            task?.cancel()
            delivery.close()
        }
    }
}
