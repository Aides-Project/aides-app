import AidesCore
import Foundation
import Testing

extension GroupServiceLinksTests {
    @Test func projectAndDocumentLinksRequireTheirOwnResourceAndSite() throws {
        let uuid = UUID().uuidString.lowercased(), hex = String(repeating: "a", count: 24)
        let site = "https://org.atlassian.net"
        let variants = [
            ("asana", "detail", "project", "asana.4.6", "https://app.asana.com/0/6/7"),
            ("trello", "cards", "board", "trello." + hex + "." + hex, "https://trello.com/c/AB12Cd34"),
            ("trello", "comments", "board", "trello." + hex + "." + hex, "https://trello.com/c/AB12Cd34#comment-" + hex),
            ("jira", "issues", "project", "jira." + uuid + ".6", site + "/browse/ABC-7"),
            ("confluence", "detail", "resource", "confluence." + uuid + ".6.1",
                site + "/wiki/pages/viewpage.action?pageId=7&pageVersion=2")
        ]
        for (profile, name, slot, selection, link) in variants {
            let operation = op(profile, name, slot)
            func read(_ target: String, _ selected: String) -> ServiceLinks? {
                let result = response(profile, ["id": profile == "trello" ? hex : "7", "key": "ABC-7",
                    "version": "2", "state": "historical", "link": target],
                    ["site": site, "root": "1", "resource": selection])
                return ServiceLinks(operation: operation, result: result, resources: [selected])
            }
            let approved = try #require(read(link, selection))
            #expect(approved.destinations.first?.url.absoluteString == link)
            #expect(!approved.matches(resource: selection + "2"))
            #expect(read(link + "&another=1", selection) == nil)
            #expect(read(link, "another") == nil)
            if profile == "asana" { #expect(read(link, "asana.4.5") == nil) }
            if profile == "jira" || profile == "confluence" {
                #expect(read(link.replacingOccurrences(of: "org.", with: "other."), selection) == nil)
            }
        }
    }

    @Test func regionTenantAndRecordStayTogetherEvenForTheSameIDs() throws {
        for (profile, domain) in [("feishu", "feishu.cn"), ("lark", "larksuite.com")] {
            let resource = profile + ".A.Folder"
            for (operation, path) in [("search", "/docx/abc"), ("blocks", "/docx/doc#abc"),
                                      ("records", "/base/b?table=t&view=v&record=abc")] {
                func load(_ host: String, _ suffix: String) -> ServiceLinks? {
                    let result = response(profile, ["id": "abc", "type": "docx",
                        "link": "https://team." + host + path + suffix], ["resource": resource])
                    return ServiceLinks(operation: op(profile, operation, "folder"), result: result, resources: [resource])
                }
                let links = try #require(load(domain, "")?.group)
                #expect(links.matches(subject: "A:ou_user", endpoint: nil))
                #expect(!links.matches(subject: "B:ou_user", endpoint: nil))
                #expect(load(domain, "&view=2") == nil)
                #expect(load(profile == "lark" ? "feishu.cn" : "larksuite.com", "") == nil)
            }
        }
    }

    @Test func boardOnlyOffersItsOwnOriginalAndVisibleItems() throws {
        let board = "https://miro.com/app/board/uXjAb=/", target = board + "?moveToWidget=42"
        func load(_ url: String) -> ServiceLinks? {
            let reply = response("miro", ["id": "42", "link": url],
                ["resource": "miro.71.uXjAb=", "board": "uXjAb=", "team": "71", "link": board])
            return ServiceLinks(operation: op("miro", "board", "board"), result: reply, resources: ["miro.71.uXjAb="])
        }
        let links = try #require(load(target))
        #expect(links.destinations.map(\.url.absoluteString) == [board, target])
        #expect(links.group?.matches(subject: "71:43", endpoint: nil) == true)
        #expect(links.group?.matches(subject: "72:43", endpoint: nil) == false)
        #expect(load(target + "0") == nil)
    }

    @Test func untrustedPublishingDomainsAndDraftsStayInert() throws {
        let blog = "demo.blogspot.com"
        func post(_ domain: String, _ state: String) -> ServiceLinks? {
            let result = response("blogger", ["id": "11", "state": state,
                "link": "https://" + domain + "/2026/03/post.html"], ["resource": "42", "domain": domain])
            return ServiceLinks(operation: op("blogger", "detail", "blog"), result: result, resources: ["42"])
        }
        #expect(post(blog, "LIVE")?.destinations.first?.domain == blog)
        #expect(post(blog, "DRAFT") == nil)
        #expect(post("blog.example.com", "LIVE") == nil)
        let host = "server.example.org", resource = "mastodon." + host + ".88"
        func status(_ origin: String) -> ServiceLinks? {
            let result = response("mastodon", ["id": "11", "author": "@sample",
                "link": "https://" + origin + "/@sample/11"],
                ["resource": resource, "instance": host, "account": host + ":88"])
            return ServiceLinks(operation: op("mastodon", "detail", "resource"), result: result, resources: [resource])
        }
        let checked = try #require(status(host)?.group)
        #expect(checked.matches(subject: host + ":88", endpoint: "https://" + host))
        #expect(!checked.matches(subject: host + ":99", endpoint: "https://" + host))
        #expect(status("remote.example.org") == nil)
    }

    @Test func sentryDoesNotNarrowTwentyDigitIdentifiersToMachineIntegers() {
        let org = String(repeating: "9", count: 20), selection = org + "/45/prod"
        let link = "https://sentry.io/organizations/" + org + "/issues/67/"
        let reply = response("sentry", ["id": "67", "link": link],
            ["organization": org, "project": "45", "environment": "prod", "resource": selection])
        let checked = ServiceLinks(operation: op("sentry", "issues", "project"), result: reply, resources: [selection])
        #expect(checked?.destinations.first?.url.absoluteString == link)
    }
}
