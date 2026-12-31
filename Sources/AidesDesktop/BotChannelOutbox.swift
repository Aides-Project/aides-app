import AidesCore
import SwiftUI

private extension BotChannelEvent {
    // Display labels follow the app language. The approved outgoing message
    // and its preview always come from body(_:) with the selected template.
    func title(in language: AppLanguage) -> String {
        switch self {
        case .project: L10n.text("Project completed.", id: "component.botChannel.event.project", language: language)
        case .task: L10n.text("Task completed.", id: "component.botChannel.event.task", language: language)
        case .failure: L10n.text("Task failed.", id: "component.botChannel.event.failure", language: language)
        }
    }
}

extension BotChannelForm {
    @ViewBuilder var notifications: some View {
        if let outbox = data.outbox {
            if let count = outbox["unknown"]?.intValue, count > 0 {
                Label(L10n.plural("component.botChannel.unverifiedCount", count: count, language: session.language),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(DesktopWarning())
            }
            let unresolved = data.deliveries.filter { !["sent", "cancelled"].contains($0.text("status")) }
            ForEach(unresolved, id: \.botReceiptID) { row in receipt(row) }
            if session.permits(.notify), data.ready {
                BotChannelDestinations(form: self)
            }
            Text(L10n.text("Subscriptions",
                           id: "component.botChannel.subscriptions", language: session.language)).desktopUIFont(.headline)
            if data.subscriptions.isEmpty {
                Text(L10n.text("No current subscriptions.",
                               id: "component.botChannel.emptySubscriptions", language: session.language))
            }
            ForEach(data.subscriptions, id: \.botSubscriptionID) { row in
                Divider()
                subscription(row)
                if session.permits(.unsubscribe) {
                    Button(L10n.text("Unsubscribe",
                                     id: "component.botChannel.unsubscribe", language: session.language), role: .destructive) {
                        session.request(.unsubscribe, row: row)
                    }
                }
            }
            if session.permits(.subscribe) {
                Text(L10n.text("Add a subscription",
                               id: "component.botChannel.addSubscription", language: session.language)).desktopUIFont(.headline)
                let targets = data.bindings.filter(data.eligible)
                if targets.isEmpty {
                    Text(L10n.text("Link an eligible chat with explicit consent and turn off mute.",
                                   id: "component.botChannel.linkEligible", language: session.language))
                }
                ForEach(targets, id: \.fieldID) { link in
                    DisclosureGroup(peer(link)) { BotChannelSubscribe(form: self, link: link) }
                }
            }
            let history = data.deliveries.filter { ["sent", "cancelled"].contains($0.text("status")) }
            if !history.isEmpty {
                DisclosureGroup(L10n.text("Delivery receipts",
                    id: "component.botChannel.deliveryReceipts", language: session.language)) {
                    ForEach(history, id: \.botReceiptID) { row in
                        Divider()
                        receipt(row)
                    }
                }
            } else if data.deliveries.isEmpty {
                Text(L10n.text("No recent receipts for these chats.",
                               id: "component.botChannel.emptyReceipts", language: session.language))
            }
        } else {
            Text(L10n.text("Read subscriptions and receipts to check the current destinations.",
                           id: "component.botChannel.readDestinations", language: session.language))
        }
    }

    @ViewBuilder func subscription(_ row: JSON) -> some View {
        Text(verbatim: peer(row)).desktopUIFont(.headline)
        if let event = BotChannelEvent(rawValue: row.text("event")), let text = event.body(row.text("template")) {
            Text(verbatim: text)
            Text(L10n.text("Status only",
                           id: "component.botChannel.statusOnly", language: session.language))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        ServiceFacts([L10n.text("Expires",
                                id: "component.botChannel.expires", language: session.language), date(row, "expiresAt")])
    }

    @ViewBuilder func receipt(_ row: JSON) -> some View {
        let status: String = switch row.text("status") {
        case "sent": L10n.text("Accepted by provider. Read status unavailable.",
                               id: "component.botChannel.sent", language: session.language)
        case "queued": L10n.text("Queued. Check again later.",
                                 id: "component.botChannel.queued", language: session.language)
        case "failed": L10n.text("Failed. Check bot and channel permissions.",
                                 id: "component.botChannel.failed", language: session.language)
        case "rateLimited": L10n.text("Rate limited. Review again after \(date(row, "retryAt"))",
                                      id: "component.botChannel.rateLimited", language: session.language)
        case "cancelled": L10n.text("Cancelled", id: "component.botChannel.cancelled", language: session.language)
        default: L10n.text("Result unknown. Verify in the chat. Do not resend.",
                           id: "component.botChannel.deliveryUnknown", language: session.language)
        }
        VStack(alignment: .leading, spacing: 6) {
            Text(status).desktopUIFont(.headline)
            if let link = data.bindings.first(where: { $0["id"] == row["binding"] }) {
                Text(verbatim: peer(link))
            }
            let event = BotChannelEvent(rawValue: row.text("event"))?.title(in: session.language)
            ServiceFacts([event ?? row.text("event"), date(row, "updatedAt")])
            DisclosureGroup(L10n.text("Receipt details",
                                      id: "component.botChannel.receiptDetails", language: session.language)) {
                ServiceFacts([L10n.text("Event ID",
                    id: "component.botChannel.receiptEventID", language: session.language), row.text("eventID")])
                ServiceFacts([L10n.text("Receipt",
                    id: "component.botChannel.receipt", language: session.language), row.text("receipt")])
                if let id = row["messageID"]?.stringValue {
                    ServiceFacts([L10n.text("Provider message ID",
                        id: "component.botChannel.providerMessageID", language: session.language), id])
                }
            }.textSelection(.enabled)
        }.desktopUIFont(.callout)
    }
}

private extension ComponentJSON {
    var botSubscriptionID: String { text("subscription") }
    var botReceiptID: String { text("receipt") }
}

private struct BotChannelDestinations: View {
    let form: BotChannelForm
    @ViewState private var event = BotChannelEvent.project
    var body: some View {
        let session = form.session
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("Eligible destinations",
                           id: "component.botChannel.destinations", language: session.language)).desktopUIFont(.headline)
            BotChannelEvents(session: session, event: $event)
            let choices = session.data.destinations(event)
            if choices.isEmpty {
                Text(L10n.text("No eligible subscription for this event. Check receiver status, consent and expiry.",
                               id: "component.botChannel.noDestination", language: session.language))
            }
            ForEach(choices, id: \.botSubscriptionID) { row in
                Divider()
                form.subscription(row)
                Text(form.audience)
                Text(L10n.text("Send once on approval. No mentions.",
                               id: "component.botChannel.sendOnce", language: session.language))
                BotChannelInput(session: session, row: row, action: .notify)
            }
        }
    }
}

private struct BotChannelEvents: View {
    let session: BotChannelSession
    @Binding var event: BotChannelEvent
    var body: some View {
        let choices = BotChannelEvent.allCases.map { DesktopOption($0, $0.title(in: session.language)) }
        DesktopPicker(L10n.text("Event", id: "component.botChannel.event", language: session.language),
                      selection: $event, options: choices)
    }
}

private struct BotChannelSubscribe: View {
    let form: BotChannelForm
    let link: ComponentJSON
    @ViewState private var event = BotChannelEvent.project
    @ViewState private var template = "status.en"
    @ViewState private var duration = "1h"

    var body: some View {
        let session = form.session
        VStack(alignment: .leading, spacing: 10) {
            BotChannelEvents(session: session, event: $event)
            DesktopPicker(L10n.text("Template", id: "component.botChannel.template", language: session.language),
                          selection: $template, options: [
                .init("status.en", "English"),
                .init("status.zh", "简体中文")
            ])
            DesktopPicker(L10n.text("Duration", id: "component.botChannel.duration", language: session.language),
                          selection: $duration, options: [
                .init("1h", L10n.plural("component.botChannel.durationHours", count: 1, language: session.language)),
                .init("1d", L10n.plural("component.botChannel.durationDays", count: 1, language: session.language)),
                .init("7d", L10n.plural("component.botChannel.durationDays", count: 7, language: session.language))
            ])
            Text(form.audience)
            Text(L10n.text("Status only",
                           id: "component.botChannel.statusOnly", language: session.language))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            Text(verbatim: event.body(template) ?? "")
            Text(L10n.text("Each notification needs separate approval.",
                           id: "component.botChannel.individualApproval", language: session.language))
            if session.data.input(.subscribe, row: link, event: event, template: template, duration: duration) != nil {
                Button(L10n.text("Review subscription",
                                 id: "component.botChannel.reviewSubscription", language: session.language)) {
                    session.request(.subscribe, row: link, event: event, template: template, duration: duration)
                }.buttonStyle(.desktopFlatProminent)
            } else {
                Text(L10n.text("Unsubscribe before changing this event.",
                               id: "component.botChannel.unsubscribeFirst", language: session.language))
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
