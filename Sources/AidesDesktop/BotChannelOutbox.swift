import AidesCore
import SwiftUI

extension BotChannelForm {
    @ViewBuilder var notifications: some View {
        if let outbox = data.outbox {
            if let count = outbox["unknown"]?.intValue, count > 0 {
                Label(label("Unknown results", "结果未知") + " · " + String(count), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(DesktopWarning())
            }
            if session.permits(.notify) {
                BotChannelDestinations(form: self)
            }
            Text(label("Subscriptions", "订阅")).desktopUIFont(.headline)
            if data.subscriptions.isEmpty { Text(label("No current subscriptions.", "暂无有效订阅。")) }
            ForEach(data.subscriptions, id: \.botSubscriptionID) { row in
                Divider()
                subscription(row)
                if session.permits(.unsubscribe) {
                    Button(label("Unsubscribe", "取消订阅"), role: .destructive) { session.request(.unsubscribe, row: row) }
                }
            }
            if session.permits(.subscribe) {
                Text(label("Add a subscription", "添加订阅")).desktopUIFont(.headline)
                let targets = data.bindings.filter(data.eligible)
                if targets.isEmpty {
                    Text(label("Link an eligible chat with explicit consent and turn off mute.", "请绑定已明确同意接收的会话，并关闭静音。"))
                }
                ForEach(targets, id: \.fieldID) { link in
                    DisclosureGroup(peer(link)) { BotChannelSubscribe(form: self, link: link) }
                }
            }
            Text(label("Delivery receipts", "发送回执")).desktopUIFont(.headline)
            if data.deliveries.isEmpty { Text(label("No recent receipts for these chats.", "这些会话暂无近期回执。")) }
            ForEach(data.deliveries, id: \.botReceiptID) { row in
                Divider()
                receipt(row)
            }
        } else {
            Text(label("Read subscriptions and receipts to check the current destinations.", "请读取订阅与回执，核对当前可发目标。"))
        }
    }

    @ViewBuilder func subscription(_ row: JSON) -> some View {
        Text(verbatim: peer(row)).desktopUIFont(.headline)
        if let event = BotChannelEvent(rawValue: row.text("event")), let text = event.body(row.text("template")) {
            Text(verbatim: label("Status only", "仅状态") + " · " + text)
        }
        Text(label("Expires", "有效期至") + " · " + date(row, "expiresAt")).desktopUIFont(.callout)
    }

    @ViewBuilder func receipt(_ row: JSON) -> some View {
        let status: String = switch row.text("status") {
        case "sent": label("Accepted by provider. Read status unavailable.", "平台已受理，无法确认已读。")
        case "queued": label("Queued. Check again later.", "已入队，请稍后核对。")
        case "failed": label("Failed. Check bot and channel permissions.", "发送失败，请检查机器人和频道权限。")
        case "rateLimited": label("Rate limited. Review again after ", "已限流，最早可重新预览时间为 ") + date(row, "retryAt")
        case "cancelled": label("Cancelled", "已取消")
        default: label("Result unknown. Verify in the chat. Do not resend.", "结果未知，请在会话中核对，勿重发。")
        }
        VStack(alignment: .leading, spacing: 6) {
            Text(status).desktopUIFont(.headline)
            if let link = data.bindings.first(where: { $0["id"] == row["binding"] }) {
                Text(verbatim: peer(link))
            }
            Text(verbatim: row.text("event") + " · " + row.text("eventID") + " · " + date(row, "updatedAt"))
            Text(verbatim: label("Receipt", "回执") + " · " + row.text("receipt"))
            if let id = row["messageID"]?.stringValue {
                Text(verbatim: label("Provider message ID", "平台消息 ID") + " · " + id)
            }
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
            Text(session.copy("Eligible destinations", "可发目标")).desktopUIFont(.headline)
            BotChannelEvents(session: session, event: $event)
            let choices = session.data.destinations(event)
            if choices.isEmpty {
                Text(session.copy("No eligible subscription for this event. Check receiver status, consent and expiry.",
                                  "该事件暂无可发订阅，请检查接收状态、同意记录和有效期。"))
            }
            ForEach(choices, id: \.botSubscriptionID) { row in
                Divider()
                form.subscription(row)
                Text(form.audience)
                Text(session.copy("Send once on approval. No mentions.", "审批后立即发送一次，不提及任何人。"))
                BotChannelInput(session: session, row: row, action: .notify)
            }
        }
    }
}

private struct BotChannelEvents: View {
    let session: BotChannelSession
    @Binding var event: BotChannelEvent
    var body: some View {
        Picker(session.copy("Event", "事件"), selection: $event) {
            ForEach(BotChannelEvent.allCases, id: \.self) { kind in
                Text(kind.body(session.copy("status.en", "status.zh")) ?? kind.rawValue).tag(kind)
            }
        }.desktopSelectionControl()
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
            Picker(session.copy("Template", "模板"), selection: $template) {
                Text(verbatim: "English").tag("status.en")
                Text(verbatim: "简体中文").tag("status.zh")
            }.desktopSelectionControl()
            Picker(session.copy("Duration", "有效期"), selection: $duration) {
                Text(session.copy("1 hour", "1 小时")).tag("1h")
                Text(session.copy("1 day", "1 天")).tag("1d")
                Text(session.copy("7 days", "7 天")).tag("7d")
            }.desktopSelectionControl()
            Text(form.audience)
            Text(verbatim: session.copy("Status only", "仅状态") + " · " + (event.body(template) ?? ""))
            Text(session.copy("Each notification needs separate approval.", "每次通知仍须单独审批。"))
            if session.data.input(.subscribe, row: link, event: event, template: template, duration: duration) != nil {
                Button(session.copy("Review subscription", "预览订阅")) {
                    session.request(.subscribe, row: link, event: event, template: template, duration: duration)
                }.buttonStyle(.desktopFlatProminent)
            } else {
                Text(session.copy("Unsubscribe before changing this event.", "如需修改，请先取消此事件的订阅。"))
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
