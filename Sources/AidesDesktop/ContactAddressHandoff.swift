import AidesCore
import SwiftUI

struct ContactAddressHandoff: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let recipient: ContactDelivery.Recipient

    init(workspace: Workspace, client: ComponentClient, binding: ComponentJSON, selection: ContactAddressSelection) {
        self.init(workspace: workspace, client: client, binding: binding, recipient: .apple(selection))
    }

    init(workspace: Workspace, client: ComponentClient, binding: ComponentJSON, recipient: ContactDelivery.Recipient) {
        self.workspace = workspace
        self.client = client
        self.binding = binding
        self.recipient = recipient
    }

    private var appleSelection: ContactAddressSelection? {
        if case .apple(let selection) = recipient { return selection }
        return nil
    }

    @ViewState private var delivery: ContactDelivery?

    var body: some View {
        let choices = client.contactDestinations(from: binding)
        Group {
            if choices.isEmpty {
                Text(L10n.text("In this Area, connect an Email view with local draft access or an Apple Calendar view with permission to add events."))
                    .desktopUIFont(.caption).foregroundStyle(ReviewSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                DesktopActionMenu {
                    ForEach(choices) { target in
                        Button { choose(target) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Label(title(target), systemImage: target.calendar == nil ? "envelope" : "calendar")
                                Text(verbatim: label(target, choices)).desktopUIFont(.callout)
                            }
                        }
                    }
                } label: {
                    Label(L10n.text("Use selected email address…"), systemImage: "person.crop.circle.badge.checkmark")
                }
                .accessibilityIdentifier("contact-address-handoff")
            }
        }
        .sheet(item: $delivery) { item in
            ContactDeliverySheet(workspace: workspace, delivery: item, title: title(item.destination),
                                 destination: label(item.destination, choices))
        }
        .onChange(of: appleSelection) {
            delivery?.close()
            delivery = nil
        }
        .onDisappear { delivery?.close() }
    }

    private func title(_ target: ContactDestination) -> String {
        target.calendar == nil ? L10n.text("Email draft") : L10n.text("Calendar invitation preview")
    }

    private func label(_ target: ContactDestination, _ choices: [ContactDestination]) -> String {
        HandoffDestinationLabel.display(scopeName(target), id: target.id,
            choices: choices.map { ($0.id, scopeName($0)) })
    }

    private func scopeName(_ target: ContactDestination) -> String {
        let scope: String
        switch target.purpose {
        case .draft(let account):
            scope = [client.accountLabel(account), target.link.text("entry"), workspace.deviceLabel(workspace.files.board.host)]
                .filter { !$0.isEmpty }.joined(separator: "\n")
        case .invitation(let device):
            scope = [target.link["apple"]?.text("label") ?? "", workspace.deviceLabel(device)].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return [client.entryTitle(target.view), scope].joined(separator: "\n")
    }

    private func choose(_ target: ContactDestination) {
        guard delivery == nil, let session = ChatSession(workspace), target.current(client) else { return }
        let origin: UUID?
        switch recipient {
        case .apple: origin = UUID(uuidString: target.sourceLink["apple"]?.text("device") ?? "")
        case .card(let card):
            guard card.current(client, destination: target) else { return }
            origin = session.device
        }
        let host = workspace.files.board.host
        delivery = ContactDelivery(client: client, destination: target, recipient: recipient, online: { [workspace] in
            ChatSession(workspace) == session && workspace.currentWorkspaceID == target.workspace &&
                workspace.state.devices.contains { $0.id == origin } &&
                (target.calendar.map { id in workspace.state.devices.contains { $0.id == id } } ??
                    (host != nil && workspace.files.board.host == host))
        }, discover: { [workspace] in
            try await workspace.authenticated().post(["apple-devices"], body: AppleDiscovery(workspace: target.workspace))
        })
    }
}

struct ContactDeliverySheet: View {
    let workspace: Workspace
    let delivery: ContactDelivery
    let title: String
    let destination: String
    @Environment(\.dismiss) private var dismiss
    @ViewState private var subject = ""
    @ViewState private var message = ""
    @ViewState private var start = Date.now.addingTimeInterval(3600)
    @ViewState private var end = Date.now.addingTimeInterval(7200)
    @ViewState private var zone = TimeZone.current
    @ViewState private var task: Task<Void, Never>?
    @ViewState private var discard = false
    @ViewState private var datesChanged = false

    private var calendar: Bool { delivery.destination.calendar != nil }
    private var sourceName: String {
        if let card = delivery.card {
            return ["Nextcloud", card.source.account.fieldName, String(card.source.account.fieldID.prefix(8)),
                    card.source.book, card.address.caption].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let source = delivery.destination.sourceLink["apple"]
        let device = UUID(uuidString: source?.text("device") ?? "")
        return [source?.text("label") ?? "", workspace.deviceLabel(device)].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var body: some View {
        VStack {
            if delivery.current, let pending = delivery.waiting {
                ComponentApprovalSheet(source: delivery.checkingCard ? sourceName + " → " + destination : destination,
                                       summary: pending.text("summary"), detail: pending["review"],
                                       devices: DecisionDevices(pending).labels(in: workspace, reviewing: true)) { choice in
                    task = Task { await delivery.decide(pending, allow: choice == true) }
                }
                .disabled(delivery.busy)
                .task { await delivery.pickup(pending) }
                .id(pending.text("approval"))
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Text(title).desktopUIFont(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if delivery.current {
                                ReviewField(title: L10n.text("Source"), value: sourceName)
                                ReviewField(title: L10n.text("Destination"), value: destination)
                                if let outcome = delivery.outcome {
                                    receipt(outcome)
                                } else {
                                    editor.disabled(delivery.busy)
                                }
                            } else {
                                Text(L10n.text("Access changed. Check Activity and select the address again."))
                                    .foregroundStyle(DesktopWarning())
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    SettingsActions(alignment: .trailing) {
                        Button(L10n.text("Close"), action: close).buttonStyle(.desktopFlat)
                            .keyboardShortcut(.cancelAction).disabled(delivery.busy)
                        if delivery.busy {
                            ProgressView().controlSize(.small)
                        } else if delivery.current, delivery.outcome == nil {
                            Button(calendar ? L10n.text("Preview invitation") : L10n.text("Review local draft")) {
                                task = Task { await delivery.confirm(subject: subject, body: message) }
                            }
                            .buttonStyle(.desktopFlatProminent)
                            .disabled(invalid)
                            .accessibilityIdentifier("contact-confirm-address")
                        }
                    }
                }
                .padding(18)
                .reviewSheetSize()
            }
        }
        .desktopUIFont(.body)
        .interactiveDismissDisabled()
        .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                              disabled: discard || delivery.busy || (delivery.current && delivery.waiting != nil)) { close() }
        .privacySensitive()
        .onChange(of: start) { datesChanged = true }
        .onChange(of: end) { datesChanged = true }
        .confirmationDialog(L10n.text("Discard unsaved changes?"), isPresented: $discard, titleVisibility: .visible) {
            Button(L10n.text("Keep editing"), role: .cancel) {}
            Button(L10n.text("Discard changes"), role: .destructive) { if !delivery.busy { dismiss() } }
        } message: {
            Text(calendar ? ccText("Discard this invitation preview and its times?", "放弃本次邀请预览及时间设置？")
                          : ccText("Discard this unsaved subject and message?", "放弃未保存的主题和正文？"))
        }
        .onDisappear {
            task?.cancel()
            delivery.close()
        }
    }

    private func close() {
        guard !discard, !delivery.busy, !delivery.current || delivery.waiting == nil else { return }
        if delivery.current, delivery.outcome == nil, datesChanged || !subject.isEmpty || !message.isEmpty {
            discard = true
        } else { dismiss() }
    }

    private var invalid: Bool {
        if calendar { return subject.trimmed.isEmpty || end <= start || subject.utf8.count > 512 }
        return subject.utf8.count > 998 || message.utf8.count > 16_384
    }

    @ViewBuilder private var editor: some View {
        if delivery.card != nil {
            Text(L10n.text("Approve a fresh check in Nextcloud first. If this address or its label changed, select it again."))
                .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
        } else {
            Text(verbatim: delivery.address).desktopContentFont()
        }
        Text(calendar
             ? L10n.text("Preview only on this Mac. Nothing will be written to Calendar. No attendees will be added or invited.")
             : L10n.text("Copy only this address into a new draft on the workspace host. Saving requires approval. Nothing will be uploaded to the mail provider or sent."))
            .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
        let field = calendar ? L10n.text("Event title") : L10n.text("Subject")
        TextField(field, text: $subject).desktopInput().accessibilityLabel(field)
        if calendar {
            SettingsField(L10n.text("Starts at")) {
                DatePicker(L10n.text("Starts at"), selection: $start).labelsHidden()
                    .desktopSelectionControl().environment(\.timeZone, zone)
            }
            SettingsField(L10n.text("Ends at")) {
                DatePicker(L10n.text("Ends at"), selection: $end).labelsHidden()
                    .desktopSelectionControl().environment(\.timeZone, zone)
            }
            Text(verbatim: zone.identifier).desktopUIFont(.caption).foregroundStyle(ReviewSecondary())
            if end <= start { Text(L10n.text("Choose an end time after the start.")).foregroundStyle(DesktopWarning()) }
        } else {
            Text(L10n.text("Message")).desktopUIFont(.callout)
            TextEditor(text: $message).desktopContentFont().scrollContentBackground(.hidden)
                .frame(minHeight: 95).desktopInput(.multiline).accessibilityLabel(L10n.text("Message"))
        }
        if subject.utf8.count > (calendar ? 512 : 998) || message.utf8.count > 16_384 {
            Text(L10n.text("This request exceeds the size limit.")).foregroundStyle(DesktopWarning())
        }
    }

    @ViewBuilder private func receipt(_ outcome: ContactDelivery.Outcome) -> some View {
        switch outcome {
        case .preview(let address):
            Text(verbatim: subject).desktopUIFont(.headline)
            Text(verbatim: address).desktopContentFont()
            Text(start, format: .dateTime.year().month().day().hour().minute()).environment(\.timeZone, zone)
            Text(end, format: .dateTime.year().month().day().hour().minute()).environment(\.timeZone, zone)
            Text(verbatim: zone.identifier).desktopUIFont(.caption).foregroundStyle(ReviewSecondary())
            Text(L10n.text("Preview only on this Mac. Nothing will be written to Calendar. No attendees will be added or invited."))
        case .saved:
            Label(L10n.text("Draft saved on the workspace host. Nothing was sent."), systemImage: "checkmark.circle")
            if Set(delivery.destination.link.strings("operations")).isSuperset(of: ["localopen", "localdrafts"]) {
                Text(L10n.text("Open local drafts in the selected Email view to continue."))
            }
        case .denied: Text(L10n.text("Permission denied."))
        case .failed: Text(L10n.text("Could not complete the handoff. Check the connection and select the address again."))
        case .unknown: Text(L10n.text("Stopped. Check Activity before retrying.")).foregroundStyle(DesktopWarning())
        case .unavailable(let reason): Text(verbatim: reason).foregroundStyle(DesktopWarning())
        }
    }
}
