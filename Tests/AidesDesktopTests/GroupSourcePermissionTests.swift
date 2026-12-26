import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupSourcePermissionTests {
    @Test func stripeAllocationPairIsExplicitAndUnrelatedReadsAreIndependent() throws {
        let source = try #require(ComponentServiceSource.source("stripe"))
        let all = ["invoices.read","allocations.read","payments.read","charges.read","subscriptions.read"]
        let choices = [ComponentJSON.object(["id":.string("stripe"),"origin":.string(source.origin)])]
        for mask in 0..<(1 << all.count) {
            let selected = all.indices.filter { mask & (1 << $0) != 0 }.map { all[$0] }
            var draft = ComponentAccountDraft(name:"Sandbox",subject:"acct_Test42",scopeText:selected.joined(separator:","))
            draft.prepareService(source)
            let missing = selected.contains("allocations.read") && !selected.contains("invoices.read")
            #expect(draft.missingServiceScopes("stripe") == (missing ? ["invoices.read"] : []))
            let fields = draft.serviceFields(installation:"fixture",entry:"stripe",choices:choices,
                                             replacing:nil,manualScopes:all,profile:nil)
            if missing || selected.isEmpty {
                #expect(fields == nil)
            } else {
                #expect(fields?["scopes"] == .array(selected.map(ComponentJSON.string)))
            }
            #expect(draft.scopes == selected)
        }
        for scope in all { #expect(GroupSourceConsent.label(scope,entry:"stripe") != nil) }
    }
}

extension GroupSourcePermissionTests {
    @Test func shopifyOrdersRequireAChoiceAndRemainIndependentOnReconnect() {
        let available = ["orders","products","inventory","locations"]
        #expect(GroupSourceConsent.initialScope("shopify",offered:available) == nil)
        #expect(GroupSourceConsent.initialScope("shopify",offered:["orders"]) == nil)
        for scope in ["orders","products","inventory","products,inventory"] {
            #expect(ComponentAccountDraft(scopeText:scope).missingServiceScopes("shopify").isEmpty)
        }
        let connection = UUID()
        func reconnect(_ previous: [String], _ offered: [String]) -> [String] {
            let row = ComponentJSON.object(["id":.string(connection.uuidString),"installation":.string("fixture"),
                "entry":.string("shopify"),"declaration":.string("shopify"),"origin":.string("https://shopify.invalid"),
                "method":.string("oauth"),"scopes":.array(previous.map(ComponentJSON.string))])
            return GroupSourceChoice.restoreScopes(connection,installation:"fixture",entry:"shopify",
                origin:"https://shopify.invalid",rows:[row],offered:offered)
        }
        #expect(reconnect(["products","inventory"], available) == ["products","inventory"])
        #expect(reconnect(["products","inventory","orders"], ["products","inventory"]) == ["products","inventory"])
        #expect(reconnect(["orders"], ["inventory"]) == [])
    }

    @Test func prerequisitesDoNotImplyWriteOrOtherUnrelatedPermissions() {
        let cases: [(String, String, [String])] = [
            ("asana","stories.write",["projects.read","stories.read","tasks.read","users.read","workspaces.read"]),
            ("asana","projects.read,tasks.read,users.read,workspaces.read,tasks.write",[]),
            ("asana","projects.read,tasks.read,users.read,workspaces.read,stories.read,stories.write",[]),
            ("jira","users",["read"]), ("jira","read,users",[]),
            ("confluence","read,tree,space,write",[]), ("confluence","search",["read","space","tree"]),
            ("miro","write",["read"]), ("blogger","write",["read"]),
            ("feishu","folder.read,base.create,base.update",["base.read"]),
            ("lark","folder.read,docs.write",["docs.read"]),
            ("polar","sleep",[]), ("googlehealth","weight",[]),
            ("mastodon","profile,publish",[]), ("mastodon","profile,save",["timeline"]),
            ("xero","reports.read",["invoices.read"]),
            ("discord","bot.send",["bot.receive"]), ("telegram","bot.send",["bot.receive"])
        ]
        for (entry,selected,expected) in cases {
            #expect(ComponentAccountDraft(scopeText:selected).missingServiceScopes(entry) == expected)
        }
    }

    @Test func summariesNeverTranslateAnUnrelatedOriginOrGrant() throws {
        for (entry, origin, method, scope) in [("stripe","https://api.stripe.com","token","invoices.read"),
              ("shopify","https://shopify.invalid","oauth","orders"),
              ("asana","https://app.asana.com","oauth","users.read")] {
            let scopes = [scope, "unknown.grant"]
            let summary = GroupSourceConsent.summary(scopes,entry:entry,declaration:entry,method:method,origin:origin)
            let expected = try #require(summary)
            #expect(expected.hasSuffix(" · unknown.grant"))
            let row = ComponentJSON.object(["entry":.string(entry),"method":.string(method),"origin":.string(origin),
                "declaration":.string(entry),"scopes":.array(scopes.map(ComponentJSON.string))])
            let connection = AccountConnectionSummary(id:UUID(),installation:UUID(),component:entry,
                entry:entry,declaration:entry,method:method,name:"Example",scopes:scopes,owner:nil,
                paused:false,status:.active,bindings:[])
            #expect(row.accountDetail == entry + " · " + expected)
            #expect(connection.scopeSummary(scopes) == expected)
            #expect(summary == GroupSourceConsent.summary(scopes,entry:entry,declaration:entry,method:method))
            #expect(GroupSourceConsent.summary(scopes,entry:entry,declaration:"other",method:method,origin:origin) == nil)
            #expect(GroupSourceConsent.summary(scopes,entry:entry,declaration:entry,method:"other",origin:origin) == nil)
            #expect(GroupSourceConsent.summary(scopes,entry:entry,declaration:entry,method:method,origin:"https://other.example") == nil)
        }
        #expect(GroupSourceConsent.label("read_all_orders", entry:"shopify") == nil)
        #expect(GroupSourceConsent.label("orders", entry:"stripe") == nil)
    }

    #if DEBUG
    @Test func bilingualScopeLabelsCoverEachGroupAccountPermission() throws {
        let suite = "aides.tests.group-permissions." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let region = ["folder.read","docs.read","docs.write","base.read","base.create","base.update"]
        let grants: [String:[String]] = [
            "asana":["users.read","workspaces.read","projects.read","tasks.read","tasks.write","stories.read","stories.write"],
            "trello":["read","write"],"jira":["read","write","users"],
            "confluence":["read","space","tree","search","write"],"miro":["read","write"],
            "feishu":region,"lark":region,"discord":["bot.receive","bot.send"],"telegram":["bot.receive","bot.send"],
            "blogger":["read","write"],"mastodon":["profile","timeline","bookmarks","save","publish"],
            "polar":["sleep","training"],"googlehealth":["sleep","activity","weight"],
            "stripe":["invoices.read","allocations.read","payments.read","charges.read","subscriptions.read"],
            "shopify":["products","inventory","orders","locations"],"hubspot":["read"],
            "xero":["invoices.read","reports.read"],"ga4":["read"],"ga4agent":["read"],
            "searchconsole":["read"],"searchconsoleagent":["read"],"sentry":["event.read"]]
        try DesktopLocalization.$shared.withValue(local) {
            for (entry,scopes) in grants {
                for scope in scopes {
                    local.language = .english
                    let en = try #require(GroupSourceConsent.label(scope,entry:entry))
                    local.language = .simplifiedChinese
                    let zh = try #require(GroupSourceConsent.label(scope,entry:entry))
                    #expect(!en.isEmpty && en != scope && en != zh)
                    #expect(zh.range(of:"[一-鿿]", options:.regularExpression) != nil)
                    if entry == "shopify", scope == "orders" {
                        #expect(en.contains("60") && zh.contains("60"))
                    }
                }
            }
        }
    }
    #endif
}
