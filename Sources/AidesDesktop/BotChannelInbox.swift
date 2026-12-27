import AidesCore
import SwiftUI

extension BotChannelForm {
    func peer(_ row: JSON) -> String {
        var items = [label("Chat", "会话") + " " + row.text("chat")]
        if row.text("sender") != row.text("chat") {
            items.append(label("User", "用户") + " " + row.text("sender"))
        }
        if !row.text("guild").isEmpty { items.append(label("Server", "服务器") + " " + row.text("guild")) }
        return items.joined(separator: "\n")
    }

    @ViewBuilder var bindings: some View {
        if !data.proposals.isEmpty {
            Text(label("Check the bot, area and IDs. Confirming replaces this sender’s previous binding in any area and discards the old inbox.",
                       "请核对机器人、领域和各项 ID。确认后会替换此发送者在任一领域的原会话绑定并清退原有来信。"))
                .foregroundStyle(DesktopWarning())
            ForEach(data.proposals, id: \.fieldID) { row in
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: peer(row)).desktopUIFont(.headline)
                        ServiceFacts([label("Expires", "有效期至"), date(row, "expires")])
                        consent(row)
                        if session.permits(.confirm) {
                            Button(label("Confirm binding", "确认绑定")) { session.request(.confirm, row: row) }
                                .buttonStyle(.desktopFlatProminent)
                        } else {
                            Text(label("Enable confirmation in this area.", "请在此领域启用确认绑定。"))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        Text(label("Linked chats", "已绑定会话")).desktopUIFont(.headline)
        if data.bindings.isEmpty {
            if data.proposals.isEmpty && session.permits(.bindcode) {
                Text(label("No bindings yet. Create a code, run /bind, then read the inbox.", "暂无绑定。请生成绑定码，执行 /bind 后读取收件箱。"))
            } else if data.proposals.isEmpty {
                Text(label("To link a chat, enable one-time codes in Area Settings.", "请在领域设置中启用一次性绑定码，以便绑定会话。"))
            }
        } else {
            Text(label("Muting cancels subscriptions and blocks sending. Receiving continues. Unlinking also removes messages.",
                       "静音将取消订阅并阻止外发，仍可收件。解除绑定还会清退来信。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        ForEach(data.bindings, id: \.fieldID) { row in
            Divider()
            Text(verbatim: peer(row)).desktopUIFont(.headline)
            ServiceFacts([label("Linked", "绑定于"), date(row, "since")])
            consent(row)
            if row.flag("muted") { Label(label("Muted", "已静音"), systemImage: "bell.slash") }
            if session.permits(.mute) {
                Button(row.flag("muted") ? label("Unmute", "取消静音") : label("Mute", "静音")) {
                    session.request(.mute, row: row)
                }
            }
            if session.permits(.unbind) {
                Button(label("Unlink and clear messages", "解除绑定并清退来信"), role: .destructive) {
                    session.request(.unbind, row: row)
                }
            }
        }
    }

    @ViewBuilder private func consent(_ row: JSON) -> some View {
        if discord && row.text("guild").isEmpty {
            Text(label("Private Discord chats can only deliver commands.", "Discord 私聊仅接收指令。"))
        } else if row.flag("consent") {
            Text(label("The recipient opted in to approved messages.", "接收方已同意接收经审批的消息。"))
            Text(audience).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        } else {
            Text(label("Receive only. The sender must opt in when linking to allow replies and notifications.",
                       "仅收件。发送者须在绑定时主动同意，才可接收回复和通知。"))
        }
    }

    @ViewBuilder var messages: some View {
        if !data.proposals.isEmpty { Text(label("Review the pending request under Bindings.", "请在「绑定」中核对待确认请求。")) }
        if data.messages.isEmpty {
            if data.ready && !data.bindings.isEmpty {
                Text(label("No incoming messages. Use /deliver from a linked chat.", "暂无来信。请从已绑定会话使用 /deliver 投递。"))
            } else if data.ready && data.proposals.isEmpty {
                Text(label("Link a chat under Bindings to receive messages.", "请先在「绑定」中添加会话以接收来信。"))
            }
        } else {
            Text(label("Latest 50 messages at most. External text cannot authorize an operation.",
                       "最多显示最新 50 条来信。外部文本无权批准操作。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        ForEach(data.messages, id: \.fieldID) { row in
            Divider()
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: row.text("text")).desktopUIFont(.body)
                    DisclosureGroup(label("Delivery ID", "投递编号")) {
                        Text(verbatim: row.fieldID).textSelection(.enabled)
                    }.desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    ServiceFacts([label("Expires", "有效期至"), date(row, "expires")])
                    if let target = data.target(row), data.eligible(target), session.permits(.reply) {
                        if data.outbox == nil {
                            Text(label("Read subscriptions and receipts before replying.", "回复前请读取订阅与回执。"))
                        } else if data.ready {
                            Text(audience)
                            BotChannelInput(session: session, row: row, action: .reply)
                        }
                    }
                    if session.permits(.dismiss) {
                        Button(label("Remove from inbox", "从收件箱删除"), role: .destructive) {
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
        let title = reply ? session.copy("Your reply", "手写回复") : session.copy("Business event ID", "业务事件 ID")
        VStack(alignment: .leading, spacing: 8) {
            Text(title).desktopUIFont(.callout)
            TextField("", text: $draft).desktopInput().accessibilityLabel(title)
                .accessibilityIdentifier("bot-" + action.rawValue + "-input")
            Text(reply ?
                session.copy("One line, up to 1,000 UTF-8 bytes. No mentions or angle brackets.", "单行，最多 1,000 个 UTF-8 字节，禁止提及和尖括号。") :
                session.copy("Enter the original ID using 1–96 letters (A–Z, a–z), digits, underscores or hyphens. The ID stays in the workspace. Keep it unchanged to prevent duplicates.",
                             "请使用原始 ID，限 1–96 个英文字母、数字、下划线或短横线。ID 仅在工作区内使用，请保持不变以免重复发送。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            Button(reply ? session.copy("Review reply", "预览回复") : session.copy("Review notification", "预览通知")) {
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
