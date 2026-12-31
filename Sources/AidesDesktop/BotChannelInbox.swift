import AidesCore
import SwiftUI

extension BotChannelForm {
    func peer(_ row: JSON) -> String {
        var items = [L10n.text("Chat \(row.text("chat"))", id: "component.botChannel.chat", language: session.language)]
        if row.text("sender") != row.text("chat") {
            items.append(L10n.text("User \(row.text("sender"))",
                                   id: "component.botChannel.user", language: session.language))
        }
        if !row.text("guild").isEmpty {
            items.append(L10n.text("Server \(row.text("guild"))",
                                   id: "component.botChannel.server", language: session.language))
        }
        return items.joined(separator: "\n")
    }

    @ViewBuilder var bindings: some View {
        if !data.proposals.isEmpty {
            Text(L10n.text("Check the bot, area and IDs. Confirming replaces this sender’s previous binding in any area and discards the old inbox.",
                           id: "component.botChannel.bindingEffects", language: session.language))
                .foregroundStyle(DesktopWarning())
            ForEach(data.proposals, id: \.fieldID) { row in
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: peer(row)).desktopUIFont(.headline)
                        ServiceFacts([L10n.text("Expires",
                            id: "component.botChannel.expires", language: session.language), date(row, "expires")])
                        consent(row)
                        if session.permits(.confirm) {
                            Button(L10n.text("Confirm binding",
                                id: "component.botChannel.confirmBinding", language: session.language)) {
                                session.request(.confirm, row: row)
                            }
                            .buttonStyle(.desktopFlatProminent)
                        } else {
                            Text(L10n.text("Enable confirmation in this area.",
                                id: "component.botChannel.enableConfirmation", language: session.language))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        Text(L10n.text("Linked chats",
                       id: "component.botChannel.linkedChats", language: session.language)).desktopUIFont(.headline)
        if data.bindings.isEmpty {
            if data.proposals.isEmpty && session.permits(.bindcode) {
                Text(L10n.text("No bindings yet. Create a code, run /bind, then read the inbox.",
                               id: "component.botChannel.createFirstBinding", language: session.language))
            } else if data.proposals.isEmpty {
                Text(L10n.text("To link a chat, enable one-time codes in Area Settings.",
                               id: "component.botChannel.enableCodes", language: session.language))
            }
        } else {
            Text(L10n.text("Muting cancels subscriptions and blocks sending. Receiving continues. Unlinking also removes messages.",
                           id: "component.botChannel.muteEffects", language: session.language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        ForEach(data.bindings, id: \.fieldID) { row in
            Divider()
            Text(verbatim: peer(row)).desktopUIFont(.headline)
            ServiceFacts([L10n.text("Linked",
                                    id: "component.botChannel.linked", language: session.language), date(row, "since")])
            consent(row)
            if row.flag("muted") {
                Label(L10n.text("Muted",
                                id: "component.botChannel.muted", language: session.language), systemImage: "bell.slash")
            }
            if session.permits(.mute) {
                Button(row.flag("muted") ?
                    L10n.text("Unmute", id: "component.botChannel.unmute", language: session.language) :
                    L10n.text("Mute", id: "component.botChannel.mute", language: session.language)) {
                    session.request(.mute, row: row)
                }
            }
            if session.permits(.unbind) {
                Button(L10n.text("Unlink and clear messages",
                                 id: "component.botChannel.unlink", language: session.language), role: .destructive) {
                    session.request(.unbind, row: row)
                }
            }
        }
    }

    @ViewBuilder private func consent(_ row: JSON) -> some View {
        if discord && row.text("guild").isEmpty {
            Text(L10n.text("Private Discord chats can only deliver commands.",
                           id: "component.botChannel.privateDiscord", language: session.language))
        } else if row.flag("consent") {
            Text(L10n.text("The recipient opted in to approved messages.",
                           id: "component.botChannel.consent", language: session.language))
            Text(audience).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        } else {
            Text(L10n.text("Receive only. The sender must opt in when linking to allow replies and notifications.",
                           id: "component.botChannel.receiveOnlyConsent", language: session.language))
        }
    }

    @ViewBuilder var messages: some View {
        if !data.proposals.isEmpty {
            Text(L10n.text("Review the pending request under Bindings.",
                           id: "component.botChannel.reviewPending", language: session.language))
        }
        if data.messages.isEmpty {
            if data.ready && !data.bindings.isEmpty {
                Text(L10n.text("No incoming messages. Use /deliver from a linked chat.",
                               id: "component.botChannel.deliveryHint", language: session.language))
            } else if data.ready && data.proposals.isEmpty {
                Text(L10n.text("Link a chat under Bindings to receive messages.",
                               id: "component.botChannel.linkFirst", language: session.language))
            }
        } else {
            Text(L10n.text("Latest 50 messages at most. External text cannot authorize an operation.",
                           id: "component.botChannel.inboxLimit", language: session.language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        ForEach(data.messages, id: \.fieldID) { row in
            Divider()
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: row.text("text")).desktopUIFont(.body)
                    DisclosureGroup(L10n.text("Delivery ID",
                        id: "component.botChannel.deliveryID", language: session.language)) {
                        Text(verbatim: row.fieldID).textSelection(.enabled)
                    }.desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    ServiceFacts([L10n.text("Expires",
                        id: "component.botChannel.expires", language: session.language), date(row, "expires")])
                    if let target = data.target(row), data.eligible(target), session.permits(.reply) {
                        if data.outbox == nil {
                            Text(L10n.text("Read subscriptions and receipts before replying.",
                                id: "component.botChannel.readBeforeReply", language: session.language))
                        } else if data.ready {
                            Text(audience)
                            BotChannelInput(session: session, row: row, action: .reply)
                        }
                    }
                    if session.permits(.dismiss) {
                        Button(L10n.text("Remove from inbox",
                            id: "component.botChannel.dismiss", language: session.language), role: .destructive) {
                            session.request(.dismiss, row: row)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: peer(row))
                    Text(verbatim: date(row, "received")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            }
        }
    }
}

/// Scoped to a single immutable message or subscription. Changing target or
/// refreshing results destroys the editor, including its unsubmitted text.
struct BotChannelInput: View {
    let session: BotChannelSession
    let row: ComponentJSON
    let action: BotChannelAction
    @ViewState private var draft = ""

    var body: some View {
        let reply = action == .reply
        let title = reply ?
            L10n.text("Your reply", id: "component.botChannel.reply", language: session.language) :
            L10n.text("Business event ID", id: "component.botChannel.eventID", language: session.language)
        VStack(alignment: .leading, spacing: 8) {
            Text(title).desktopUIFont(.callout)
            TextField("", text: $draft).desktopInput().accessibilityLabel(title)
                .accessibilityIdentifier("bot-" + action.rawValue + "-input")
            Text(reply ?
                L10n.text("One line, up to 1,000 UTF-8 bytes. No mentions or angle brackets.",
                          id: "component.botChannel.replyFormat", language: session.language) :
                L10n.text("Enter the original ID using 1–96 letters (A–Z, a–z), digits, underscores or hyphens. The ID stays in the workspace. Keep it unchanged to prevent duplicates.",
                          id: "component.botChannel.eventIDFormat", language: session.language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            Button(reply ?
                L10n.text("Review reply", id: "component.botChannel.reviewReply", language: session.language) :
                L10n.text("Review notification",
                          id: "component.botChannel.reviewNotification", language: session.language)) {
                session.request(action, row: row, typed: draft)
            }
            .buttonStyle(.desktopFlatProminent)
            .disabled(session.data.input(action, row: row, typed: draft) == nil)
            .accessibilityIdentifier("bot-" + action.rawValue)
        }
        .preference(key: SettingsDraftKey.self, value: !draft.isEmpty)
        .preference(key: SettingsBusyKey.self, value: !draft.isEmpty && session.busy)
    }
}
