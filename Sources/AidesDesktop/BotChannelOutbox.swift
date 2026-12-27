import AidesCore
import SwiftUI

extension BotChannelForm {
    @ViewBuilder var notifications: some View {
        if let outbox = data.outbox {
            if let count = outbox["unknown"]?.intValue, count > 0 {
                Label(label("Unverified deliveries (\(count)). Check the chat before sending anything else.",
                            "有 \(count) 条发送结果尚未核实。请先核对会话，勿重发。"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(DesktopWarning())
            }
            let unresolved = data.deliveries.filter { !["sent", "cancelled"].contains($0.text("status")) }
            ForEach(unresolved, id: \.botReceiptID) { row in receipt(row) }
            if session.permits(.notify), data.ready {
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
            let history = data.deliveries.filter { ["sent", "cancelled"].contains($0.text("status")) }
            if !history.isEmpty {
                DisclosureGroup(label("Delivery receipts", "发送回执")) {
                    ForEach(history, id: \.botReceiptID) { row in
                        Divider()
                        receipt(row)
                    }
                }
            } else if data.deliveries.isEmpty {
                Text(label("No recent receipts for these chats.", "这些会话暂无近期回执。"))
            }
        } else {
            Text(label("Read subscriptions and receipts to check the current destinations.", "请读取订阅与回执，核对当前可发目标。"))
        }
    }

    @ViewBuilder func subscription(_ row: JSON) -> some View {
        Text(verbatim: peer(row)).desktopUIFont(.headline)
        if let event = BotChannelEvent(rawValue: row.text("event")), let text = event.body(row.text("template")) {
            Text(verbatim: text)
            Text(label("Status only", "仅状态")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        ServiceFacts([label("Expires", "有效期至"), date(row, "expiresAt")])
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
            let event = BotChannelEvent(rawValue: row.text("event"))?.body(label("status.en", "status.zh"))
            ServiceFacts([event ?? row.text("event"), date(row, "updatedAt")])
            DisclosureGroup(label("Receipt details", "回执详情")) {
                ServiceFacts([label("Event ID", "事件 ID"), row.text("eventID")])
                ServiceFacts([label("Receipt", "回执"), row.text("receipt")])
                if let id = row["messageID"]?.stringValue {
                    ServiceFacts([label("Provider message ID", "平台消息 ID"), id])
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
        DesktopPicker(session.copy("Event", "事件"), selection: $event, options: BotChannelEvent.allCases.map { kind in
            DesktopOption(kind, kind.body(session.copy("status.en", "status.zh")) ?? kind.rawValue)
        })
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
            DesktopPicker(session.copy("Template", "模板"), selection: $template, options: [
                .init("status.en", "English"),
                .init("status.zh", "简体中文")
            ])
            DesktopPicker(session.copy("Duration", "有效期"), selection: $duration, options: [
                .init("1h", session.copy("1 hour", "1 小时")),
                .init("1d", session.copy("1 day", "1 天")),
                .init("7d", session.copy("7 days", "7 天"))
            ])
            Text(form.audience)
            Text(session.copy("Status only", "仅状态")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            Text(verbatim: event.body(template) ?? "")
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
