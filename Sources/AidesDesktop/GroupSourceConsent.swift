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
        case "shopify": return nil // Stock and protected order data each require an explicit choice.
        case "mastodon": initial = "profile"
        case "trello", "miro", "blogger", "jira": initial = "read"
        default: return nil
        }
        return offered.contains(initial) ? initial : nil
    }

    /// In the account directory the origin is omitted. In a component
    /// catalog it must also match before we translate a permission.
    static func summary(_ scopes: [String], entry: String, declaration: String,
                        method: String, origin: String? = nil) -> String? {
        guard entry == declaration, HostCapability.isGroupProfile(entry),
              method == (ComponentServiceSource.source(entry)?.method ?? "oauth") else { return nil }
        if let origin, ComponentServiceSource.source(entry)?.origin != origin,
           !ComponentOAuthService.matches(entry:entry,declaration:declaration,origin:origin) { return nil }
        let labels = scopes.map { label($0, entry:entry) ?? $0 }
        return labels != scopes ? labels.joined(separator:" · ") : nil
    }

    static func label(_ scope: String, entry: String) -> String? {
        switch (entry, scope) {
        case ("asana","users.read"): ccText("Verify your Asana account and read team members", "验证 Asana 账户并读取团队成员")
        case ("asana","workspaces.read"): ccText("Read Asana workspaces", "读取 Asana 工作区")
        case ("asana","projects.read"): ccText("Read projects and sections", "读取项目和分区")
        case ("asana","tasks.read"): ccText("Read tasks and subtasks", "读取任务和子任务")
        case ("asana","tasks.write"): ccText("Create and update tasks", "创建和修改任务")
        case ("asana","stories.read"): ccText("Read task comments", "读取任务评论")
        case ("asana","stories.write"): ccText("Post task comments", "发表任务评论")
        case ("trello","read"): ccText("Read boards, lists, cards and comments", "读取看板、列表、卡片和评论")
        case ("trello","write"): ccText("Create, change or archive cards and post comments", "创建、修改或归档卡片并发表评论")
        case ("jira","read"): ccText("Read issues, comments and workflow steps", "读取事项、评论和工作流步骤")
        case ("jira","write"): ccText("Create or update issues and post comments", "创建或修改事项并发表评论")
        case ("confluence","read"): ccText("Read pages and compare versions", "读取页面并比较版本")
        case ("confluence","write"): ccText("Save drafts and publish page changes", "保存草稿并发布页面更改")
        case ("miro","read"): ccText("Read boards, frames and items", "读取白板、画框和对象")
        case ("miro","write"): ccText("Create, edit and move board items", "创建、编辑和移动白板对象")
        case ("blogger","read"): ccText("List blogs and read posts and drafts", "列出博客并读取文章和草稿")
        case ("blogger","write"): ccText("Save drafts and publish or schedule posts", "保存草稿、发布文章或安排定时发布")
        case ("shopify","products"): ccText("Read products and variants", "读取商品和商品变体")
        case ("shopify","inventory"): ccText("Read inventory items, stock levels and location names", "读取库存项、库存数量和库位名称")
        case ("shopify","locations"): ccText("Read additional location details (optional)", "读取更多库位信息（可选）")
        case ("shopify","orders"):
            ccText("Read order amounts, payment and fulfillment status for up to 60 days (optional)",
                   "读取最近最多 60 天的订单金额、付款状态和履约状态（可选）")
        case ("mastodon","profile"): ccText("Verify your account on this instance", "验证你在此实例上的账户")
        case ("mastodon","timeline"): ccText("Read posts and your home timeline", "读取帖子和主页时间线")
        case ("mastodon","bookmarks"): ccText("Read your bookmarks", "读取书签")
        case ("mastodon","save"): ccText("Add or remove bookmarks", "添加或移除书签")
        case ("mastodon","publish"): ccText("Publish reviewed posts", "发布已确认的帖子")
        case ("stripe","payments.read"): ccText("Read sandbox payment intents and amounts received", "读取沙箱支付意向和已收金额")
        case ("stripe","charges.read"): ccText("Read charge attempts for a payment", "读取一笔支付的扣款尝试记录")
        case ("stripe","invoices.read"): ccText("Read invoices, outstanding balances and overdue totals", "读取发票、未付余额和逾期汇总")
        case ("stripe","allocations.read"):
            ccText("Read payments applied to invoices", "读取发票的收款分配明细")
        case ("stripe","subscriptions.read"): ccText("Read subscription and cancellation status", "读取订阅和取消状态")
        case ("xero",_): XeroConsent.permission(scope)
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
                if scopes.contains("weight") {
                    Text(ccText("The Google permission covers health measurements. Aides requests only weight. To withdraw this permission at Google, revoke access there and reconnect with the remaining choices.",
                                "Google 的权限涵盖多项身体测量数据，Aides 仅请求体重。如要在 Google 端收回此权限，请先撤销授权，再仅连接要保留的指标。"))
                }
            } else if entry == "polar" {
                Text(ccText("A reviewed sign-in service exchanges Polar credentials. The workspace host requests your readings directly from Polar.",
                            "经审核的登录服务负责交换 Polar 凭据。工作区主机直接向 Polar 请求读数。"))
                if scopes.contains("training") {
                    Text(ccText("Training can include average heart rate. Choose whether to show it when you run the report.",
                                "训练记录可能包含平均心率。生成报告时可另行选择是否显示。"))
                }
            }
            Text(ccText("For your personal review, the workspace host reads the selected records and displays reports on authorized workspace devices. Widgets hide readings until you choose a metric.",
                        "工作区主机仅为你个人回顾读取所选记录，在已授权的工作区设备上显示报告。小组件默认隐藏读数，需单独选择指标才会显示。"))
            Text(ccText("Aides keeps readings and reports in memory only. Close the report or hide the widget result to clear them. They stay out of AI, search, logs, memory features, automation and third-party sharing.",
                        "读数和报告仅暂存在内存中，关闭报告或隐藏小组件结果即可清除。数据不会进入 AI、搜索、日志、记忆功能或自动化，也不会分享给第三方。"))
            Text(ccText("The host keeps your connection until you disconnect it in Settings → Accounts. You can also revoke access at the provider. Original records stay with the provider.",
                        "主机会保留连接，直至你在「设置 → 账户」中断开。你也可以在服务提供方撤销授权。原始记录仍留在服务方。"))
            Toggle(ccText("Allow display of the selected health data", "允许显示所选健康数据"), isOn: $accepted)
                .toggleStyle(.switch).disabled(scopes.isEmpty)
                .accessibilityIdentifier("health-display-consent-" + entry)
        } header: {
            DesktopSectionHeader(entry == "polar"
                ? ccText("How Aides uses Polar data", "Aides 如何使用 Polar 数据")
                : ccText("How Aides uses Google Health data", "Aides 如何使用 Google Health 数据"))
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
