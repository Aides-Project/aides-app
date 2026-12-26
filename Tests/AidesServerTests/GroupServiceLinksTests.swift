import AidesCore
import Foundation
import Testing

struct GroupServiceLinksTests {
    typealias Value = ComponentJSON
    func op(_ profile: String, _ id: String, _ slot: String? = nil,
            caller: String = "view", action: String = "read") -> Value {
        var fields: [String: Value] = ["id": .string(id), "availability": .array([.string(caller)]),
            "execution": .object(["adapter": .string("host"), "version": .number(1),
                "capability": .string("service"), "action": .string(action),
                "profile": .object(["id": .string(profile)])])]
        if let slot {
            fields["connection"] = .string(profile)
            fields["resources"] = .array([.string(slot)])
        }
        return .object(fields)
    }

    func response(_ source: String, _ row: [String: String], _ extra: [String: String] = [:]) -> Value {
        var result = extra.mapValues(Value.string)
        result["source"] = .string(source)
        result["status"] = result["status"] ?? .string("ok")
        result["items"] = .array([.object(row.mapValues(Value.string))])
        return .object(result)
    }

    @Test func sandboxOnlyWithExactParentAndNoAmbiguousSelection() throws {
        let account = "acct_Test42", base = "https://dashboard.stripe.com/acct_Test42/test/"
        let cases = [
            ("payments", "pi_A", "payments/pi_A"), ("charges", "ch_C", "payments/pi_A"),
            ("invoices", "in_B", "invoices/in_B"), ("allocations", "inpay_D", "invoices/in_B"),
            ("subscriptions", "sub_E", "subscriptions/sub_E")
        ]
        for (name, id, path) in cases {
            let operation = op("stripe", name, "account")
            let url = base + path
            func links(_ link: String, _ env: String = "sandbox", _ resources: [String]? = nil) -> ServiceLinks? {
                let result = response("stripe", ["id": id, "link": link, "payment": "pi_A", "invoice": "in_B"],
                                      ["environment": env])
                return ServiceLinks(operation: operation, result: result, resources: resources ?? [account])
            }
            let checked = try #require(links(url))
            #expect(ServiceLinks.privateOutput(operation))
            #expect(checked.matches(resource: account))
            #expect(!checked.matches(resource: nil))
            #expect(!checked.matches(resource: "acct_Other"))
            #expect(checked.group?.matches(subject: account, endpoint: nil) == true)
            #expect(checked.group?.matches(subject: "acct_Other", endpoint: nil) == false)
            #expect(links(url, "live") == nil)
            #expect(links(url, "sandbox", [account, "acct_Other"]) == nil)
            for wrong in ["?x", "#", "?", "#section", "/..", "%2f", "2"] { #expect(links(url + wrong) == nil) }
            for wrong in ["/", "/test/", "/acct_Other/test/", "/acct_Test42/live/"] {
                #expect(links("https://dashboard.stripe.com" + wrong + path) == nil)
            }
        }
        #expect(!ServiceLinks.privateOutput(op("stripe", "overdue", "account")))
    }

    @Test func storeAndPortalRequireTheRightObjectTypeAndBoundOrigin() throws {
        let shop = "demo.myshopify.com"
        for (name, path) in [("products", "products/12"), ("variants", "products/23/variants/12"),
                             ("locations", "settings/locations/12"), ("levels", "settings/locations/12"),
                             ("orders", "orders/12")] {
            let operation = op("shopify", name, "shop")
            func load(_ host: String) -> ServiceLinks? {
                let result = response("Shopify", ["id": "12", "location": "12", "product": "23",
                    "url": "https://" + host + "/admin/" + path], ["resource": shop])
                return ServiceLinks(operation: operation, result: result, resources: [shop])
            }
            let group = try #require(load(shop)?.group)
            #expect(group.matches(subject: shop + ":42", endpoint: "https://" + shop))
            #expect(!group.matches(subject: shop + ":42", endpoint: "https://other.myshopify.com"))
            #expect(load("other.myshopify.com") == nil)
        }
        for name in ["contacts", "deals", "followup"] {
            let kind = name == "contacts" ? "0-1" : "0-3"
            let url = "https://app.hubspot.com/contacts/42/record/" + kind + "/23"
            let result = response("HubSpot", ["id": "23", "url": url], ["resource": "42"])
            let group = try #require(ServiceLinks(operation: op("hubspot", name, "portal"),
                result: result, resources: ["42"])?.group)
            #expect(group.matches(subject: "42:45", endpoint: nil))
            #expect(!group.matches(subject: "45:42", endpoint: nil))
            let other = name == "contacts" ? "deals" : "contacts"
            #expect(ServiceLinks(operation: op("hubspot", other, "portal"), result: result, resources: ["42"]) == nil)
        }
    }

    @Test func sentryBindsRowColumnProjectEnvironmentAndDeploymentToTheSameRelease() throws {
        let sha = String(repeating: "a", count: 40)
        let selection = "12/34/prod/a/repo/team/app/dpl_23/" + sha
        let row = ["id": "45", "link": "https://sentry.io/organizations/12/issues/45/",
            "github": "https://github.com/a/repo/commit/" + sha, "vercel": "https://vercel.com/team/app/dpl_23",
            "association": "deployment", "commit": sha, "release": "app@" + sha]
        let operation = op("sentry", "detail", "project")
        func load(_ row: [String: String], _ grant: String, _ op: Value) -> ServiceLinks? {
            let result = response("sentry", row, ["organization": "12", "project": "34",
                "environment": "prod", "resource": grant])
            return ServiceLinks(operation: op, result: result, resources: [grant])
        }
        let checked = try #require(load(row, selection, operation))
        let group = try #require(checked.group)
        #expect(checked.destinations.count == 3)
        #expect(group.matches(subject: "12", endpoint: nil))
        #expect(!group.matches(subject: "34", endpoint: nil))
        #expect(!checked.matches(resource: "12/34/prod"))
        let visible = GroupServiceLinks.removingTargets(.object(row.mapValues(Value.string)))
        for key in ["github", "vercel", "link"] {
            #expect(visible[key] == nil)
            #expect(group.destination(column: key, item: visible, index: 0)?.url.absoluteString == row[key])
            #expect(group.destination(column: key, item: visible, index: 1) == nil)
            #expect(group.destination(column: key, item: .object(["id": .string("45")]), index: 0) == nil)
        }
        #expect(group.destination(column: "release", item: visible, index: 0) == nil)
        for altered in ["github", "vercel", "commit", "release", "link", "id", "association"] {
            var invalid = row
            invalid[altered] = (row[altered] ?? "") + "1"
            #expect(load(invalid, selection, operation) == nil)
        }
        for grant in ["12/34/prod", "12/34/dev/a/repo", "12/34/prod/a/other", selection + "a"] {
            #expect(load(row, grant, operation) == nil)
        }
        for changed in [op("sentry", "issues", "project"), op("sentry", "detail", "project", caller: "widget"),
                        op("sentry", "detail", "project", action: "update"), op("sentry", "detail", "other")] {
            #expect(load(row, selection, changed) == nil)
        }
    }
}
