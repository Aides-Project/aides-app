import AidesCore
import SwiftUI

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
                Text(L10n.text("Check Activity before copying this event again."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            } else if !targets.isEmpty {
                Menu {
                    ForEach(targets) { target in
                        Button { choose(target) } label: {
                            Text(verbatim: label(target.link, target.device) + " · " + target.id.prefix(8))
                        }
                    }
                } label: {
                    Label(L10n.text("Copy event title to Reminders…"), systemImage: "checklist")
                }
                .desktopSelectionControl()
                .accessibilityIdentifier("calendar-reminder-handoff")
            }
        }
        .sheet(item: $delivery) { item in
            CalendarReminderSheet(workspace: workspace, delivery: item,
                source: label(item.target.sourceLink, item.target.sourceDevice),
                destination: label(item.target.link, item.target.device))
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
        [link["apple"]?.text("label") ?? "", workspace.deviceLabel(device), String(link.fieldID.prefix(8))]
            .joined(separator: " · ")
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
                    .task { await delivery.pickup(pending) }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Text(L10n.text("Copy event title to Reminders")).desktopUIFont(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if delivery.current {
                                Text(verbatim: L10n.text("Source") + " · " + source)
                                    .desktopUIFont(.callout).foregroundStyle(.secondary)
                                Text(verbatim: L10n.text("Destination") + " · " + destination)
                                    .desktopUIFont(.callout)
                                Text(verbatim: delivery.selection.title).desktopContentFont()
                                Text(verbatim: L10n.text("Starts at") + " · " + delivery.selection.start)
                                    .desktopUIFont(.caption).foregroundStyle(.secondary)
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
                                Text(L10n.text("Access changed. Check Activity and select the event again."))
                                    .foregroundStyle(DesktopWarning())
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    HStack {
                        Button(L10n.text("Close")) { dismiss() }
                            .keyboardShortcut(.cancelAction).buttonStyle(.desktopFlat).disabled(delivery.busy)
                        Spacer()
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
                .frame(minWidth: 360, idealWidth: 480, minHeight: 350, idealHeight: 390)
            }
        }
        .interactiveDismissDisabled()
        .desktopUIFont(.body)
        .privacySensitive()
        .onDisappear {
            task?.cancel()
            delivery.close()
        }
    }
}
