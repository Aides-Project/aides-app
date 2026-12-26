import AidesCore
import Foundation
import SwiftUI

enum GroupSourceConsent {
    static func isHealth(_ id: String) -> Bool { id == "googlehealth" || id == "polar" }

    /// The host may expose fewer reviewed metrics than the application
    /// supports. The browser must never request additional Google products.
    static func google(_ id: String) -> (origin: String, permissions: [String:String])? {
        switch id {
        case "ga4", "ga4agent":
            ("https://analyticsdata.googleapis.com", ["read": "analytics.readonly"])
        case "searchconsole", "searchconsoleagent":
            ("https://www.googleapis.com", ["read": "webmasters.readonly"])
        case "blogger":
            ("https://www.googleapis.com", ["read": "blogger.readonly", "write": "blogger"])
        case "googlehealth":
            ("https://health.googleapis.com", ["sleep": "googlehealth.sleep.readonly",
                "activity": "googlehealth.activity_and_fitness.readonly",
                "weight": "googlehealth.health_metrics_and_measurements.readonly"])
        default: nil
        }
    }

    static func acceptsGoogle(_ profile: ComponentJSON, map: [String:String], required: Set<String>) -> Bool {
        guard let product = google(profile.fieldID) else { return false }
        let permissions = product.permissions.mapValues { "https://www.googleapis.com/auth/" + $0 }
        return profile.text("origin") == product.origin && profile.text("ecosystem") == "google" &&
            profile.text("issuer") == "https://accounts.google.com" &&
            profile.text("authorizationURL") == "https://accounts.google.com/o/oauth2/v2/auth" &&
            required == ["openid"] && !map.isEmpty && map.allSatisfy { permissions[$0.key] == $0.value }
    }

    static func googleQuery(_ query: [URLQueryItem]) -> Bool {
        let fixed = ["access_type": "offline", "include_granted_scopes": "false", "prompt": "select_account consent"]
        return fixed.allSatisfy { key, value in
            let matches = query.filter { $0.name == key }
            return matches.count == 1 && matches.first?.value == value
        }
    }

    static func initialScope(_ entry: String, offered: [String]) -> String? {
        let initial: String
        switch entry {
        case "mastodon": initial = "profile"
        case "trello", "miro", "blogger", "jira": initial = "read"
        default: return nil
        }
        return offered.contains(initial) ? initial : nil
    }

    static func label(_ scope: String, entry: String) -> String? {
        switch (entry, scope) {
        case ("mastodon","profile"): ccText("Verify your account on this instance", "验证你在此实例上的账户")
        case ("mastodon","timeline"): ccText("Read posts and your home timeline", "读取帖子和主页时间线")
        case ("mastodon","bookmarks"): ccText("Read your bookmarks", "读取书签")
        case ("mastodon","save"): ccText("Add or remove bookmarks", "添加或移除书签")
        case ("mastodon","publish"): ccText("Publish reviewed posts", "发布已确认的帖子")
        case ("sentry","event.read"): ccText("Read issues and events", "读取问题和事件")
        case ("hubspot","read"): ccText("Read records available to this HubSpot user", "读取当前 HubSpot 用户可访问的记录")
        case ("confluence","tree"): ccText("Read the page hierarchy", "读取页面层级")
        case ("confluence","space"): ccText("Read space details", "读取空间信息")
        case ("confluence","search"): ccText("Search pages in the selected tree", "在所选页面树内搜索")
        case ("jira","users"): ccText("Read project members", "读取项目成员")
        case ("feishu","folder.read"), ("lark","folder.read"): ccText("Read files in the selected folder", "读取所选文件夹中的文件")
        case ("feishu","docs.read"), ("lark","docs.read"): ccText("Read documents", "读取文档")
        case ("feishu","docs.write"), ("lark","docs.write"): ccText("Edit documents", "编辑文档")
        case ("feishu","base.read"), ("lark","base.read"): ccText("Read Base records", "读取多维表格记录")
        case ("feishu","base.create"), ("lark","base.create"): ccText("Create Base records", "新增多维表格记录")
        case ("feishu","base.update"), ("lark","base.update"): ccText("Edit Base records", "修改多维表格记录")
        case ("googlehealth", "sleep"), ("polar", "sleep"): ccText("Read sleep records", "读取睡眠记录")
        case ("googlehealth", "activity"): ccText("Read activity and exercise", "读取活动和运动记录")
        case ("googlehealth", "weight"): ccText("Read health metrics for weight trends", "读取用于体重趋势的健康指标")
        case ("polar", "training"): ccText("Read training sessions", "读取训练记录")
        case ("discord", "bot.receive"), ("telegram", "bot.receive"):
            ccText("Receive commands from linked chats", "接收已绑定会话的指令")
        case ("discord", "bot.send"), ("telegram", "bot.send"):
            ccText("Send approved replies and notifications", "发送已批准的回复和通知")
        case ("ga4", "read"), ("ga4agent", "read"): ccText("Read Google Analytics reports", "读取 Google Analytics 报表")
        case ("searchconsole", "read"), ("searchconsoleagent", "read"):
            ccText("Read Search Console performance", "读取 Search Console 搜索表现")
        default: nil
        }
    }
}

struct HealthSourceConsent: View {
    let entry: String
    let scopes: [String]
    @Binding var accepted: Bool

    var body: some View {
        Section {
            if entry == "googlehealth" {
                Text(ccText("First set up your profile in the Google Health mobile app with the same personal Google Account.",
                            "请先在 Google Health 手机应用中使用同一个个人 Google 账户建立档案。"))
            }
            Text(ccText("The workspace host reads only your selected health data for charts and details on authorized workspace devices. These readings are excluded from AI, search, memory and background sharing.",
                        "工作区主机仅为已授权设备上的图表和详情读取所选健康数据。读数不会交给 AI、搜索、记忆或后台共享。"))
            Text(ccText("Health readings are displayed without saving a copy. Close the view to discard them. The host keeps your connection until you disconnect it in Settings → Accounts. You can also revoke access at the provider. Disconnecting leaves the original records there.",
                        "健康读数仅用于显示，不保存副本，关闭页面即丢弃。主机会保留连接，直至你在「设置 → 账户」中断开。你也可以在服务提供方撤销授权。断开连接不会删除服务方的原始记录。"))
            Toggle(ccText("Allow display of the selected health data", "允许显示所选健康数据"), isOn: $accepted)
                .toggleStyle(.switch).disabled(scopes.isEmpty)
                .accessibilityIdentifier("health-display-consent-" + entry)
        } header: {
            DesktopSectionHeader(ccText("Health data access", "健康数据访问"))
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
