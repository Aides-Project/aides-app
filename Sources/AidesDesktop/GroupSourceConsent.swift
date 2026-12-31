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
        return labels != scopes ? labels.joined(separator: "\n") : nil
    }

    static func label(_ scope: String, entry: String) -> String? {
        switch (entry, scope) {
        case ("asana","users.read"): L10n.text("Verify your Asana account and read team members")
        case ("asana","workspaces.read"): L10n.text("Read Asana workspaces")
        case ("asana","projects.read"): L10n.text("Read projects and sections")
        case ("asana","tasks.read"): L10n.text("Read tasks and subtasks")
        case ("asana","tasks.write"): L10n.text("Create and update tasks")
        case ("asana","stories.read"): L10n.text("Read task comments")
        case ("asana","stories.write"): L10n.text("Post task comments")
        case ("trello","read"): L10n.text("Read boards, lists, cards and comments")
        case ("trello","write"): L10n.text("Create, change or archive cards and post comments")
        case ("jira","read"): L10n.text("Read issues, comments and workflow steps")
        case ("jira","write"): L10n.text("Create or update issues and post comments")
        case ("confluence","read"): L10n.text("Read pages and compare versions")
        case ("confluence","write"): L10n.text("Save drafts and publish page changes")
        case ("miro","read"): L10n.text("Read boards, frames and items")
        case ("miro","write"): L10n.text("Create, edit and move board items")
        case ("blogger","read"): L10n.text("List blogs and read posts and drafts")
        case ("blogger","write"): L10n.text("Save drafts and publish or schedule posts")
        case ("shopify","products"): L10n.text("Read products and variants")
        case ("shopify","inventory"): L10n.text("Read inventory items, stock levels and location names")
        case ("shopify","locations"): L10n.text("Read additional location details (optional)")
        case ("shopify","orders"):
            L10n.text("Read order amounts, payment and fulfillment status for up to 60 days (optional)")
        case ("mastodon","profile"): L10n.text("Verify your account on this instance")
        case ("mastodon","timeline"): L10n.text("Read posts and your home timeline")
        case ("mastodon","bookmarks"): L10n.text("Read your bookmarks")
        case ("mastodon","save"): L10n.text("Add or remove bookmarks")
        case ("mastodon","publish"): L10n.text("Publish reviewed posts")
        case ("stripe","payments.read"): L10n.text("Read sandbox payment intents and amounts received")
        case ("stripe","charges.read"): L10n.text("Read charge attempts for a payment")
        case ("stripe","invoices.read"): L10n.text("Read invoices, outstanding balances and overdue totals")
        case ("stripe","allocations.read"):
            L10n.text("Read payments applied to invoices")
        case ("stripe","subscriptions.read"): L10n.text("Read subscription and cancellation status")
        case ("xero",_): XeroConsent.permission(scope)
        case ("sentry","event.read"): L10n.text("Read issues and events")
        case ("hubspot","read"): L10n.text("Read records available to this HubSpot user")
        case ("confluence","tree"): L10n.text("Read the page hierarchy")
        case ("confluence","space"): L10n.text("Read space details")
        case ("confluence","search"): L10n.text("Search pages in the selected tree")
        case ("jira","users"): L10n.text("Read project members")
        case ("feishu","folder.read"), ("lark","folder.read"): L10n.text("Read files in the selected folder")
        case ("feishu","docs.read"), ("lark","docs.read"): L10n.text("Read documents")
        case ("feishu","docs.write"), ("lark","docs.write"): L10n.text("Edit documents")
        case ("feishu","base.read"), ("lark","base.read"): L10n.text("Read Base records")
        case ("feishu","base.create"), ("lark","base.create"): L10n.text("Create Base records")
        case ("feishu","base.update"), ("lark","base.update"): L10n.text("Edit Base records")
        case ("googlehealth", "sleep"), ("polar", "sleep"): L10n.text("Read sleep records")
        case ("googlehealth", "activity"): L10n.text("Read activity and exercise")
        case ("googlehealth", "weight"): L10n.text("Read health metrics for weight trends")
        case ("polar", "training"): L10n.text("Read training sessions")
        case ("discord", "bot.receive"), ("telegram", "bot.receive"):
            L10n.text("Receive commands from linked chats")
        case ("discord", "bot.send"), ("telegram", "bot.send"):
            L10n.text("Send approved replies and notifications")
        case ("ga4", "read"), ("ga4agent", "read"): L10n.text("Read Google Analytics reports")
        case ("searchconsole", "read"), ("searchconsoleagent", "read"):
            L10n.text("Read Search Console performance")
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
                Text(L10n.text("First set up your profile in the Google Health mobile app with the same personal Google Account."))
                if scopes.contains("weight") {
                    Text(L10n.text("The Google permission covers health measurements. Aides requests only weight. To withdraw this permission at Google, revoke access there and reconnect with the remaining choices."))
                }
            } else if entry == "polar" {
                Text(L10n.text("A reviewed sign-in service exchanges Polar credentials. The workspace host requests your readings directly from Polar."))
                if scopes.contains("training") {
                    Text(L10n.text("Training can include average heart rate. Choose whether to show it when you run the report."))
                }
            }
            Text(L10n.text("For your personal review, the workspace host reads the selected records and displays reports on authorized workspace devices. Widgets hide readings until you choose a metric."))
            Text(L10n.text("Aides keeps readings and reports in memory only. Close the report or hide the widget result to clear them. They stay out of AI, search, logs, memory features, automation and third-party sharing."))
            Text(L10n.text("The host keeps your connection until you disconnect it in Settings → Accounts. You can also revoke access at the provider. Original records stay with the provider."))
            Toggle(L10n.text("Allow display of the selected health data"), isOn: $accepted)
                .toggleStyle(.switch).disabled(scopes.isEmpty)
                .accessibilityIdentifier("health-display-consent-" + entry)
        } header: {
            DesktopSectionHeader(entry == "polar"
                ? L10n.text("How Aides uses Polar data")
                : L10n.text("How Aides uses Google Health data"))
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
