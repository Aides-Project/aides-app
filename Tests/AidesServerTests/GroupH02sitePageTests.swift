import Foundation
import Testing
@testable import AidesServer

struct GroupH02sitePageTests {
    private let instance = "https://social.example:8443/instance"
    private func valid(_ items: [URLQueryItem]) -> Bool {
        items.count == 1 && items.first?.name == "max_id" &&
            items.first?.value?.wholeMatch(of: /[0-9]{1,24}/) != nil
    }

    @Test func linkRelationsQueriesAndBudget() throws {
        let site = try ServiceInstance(bound: instance, privateNetwork: false)
        let home = try site.endpoint.url(segments: ["api", "v1", "timelines", "home"])
        var pages = ServicePagination(initial: home, maxPages: 3)
        let older = home.absoluteString + "?max_id=100"
        let prev = "<" + home.absoluteString + "?min_id=250>; rel=\"prev\""
        let header = "<" + older + ">; rel=\"next\", " + prev
        let page = try #require(site.nextLink(header, from: home, pages: &pages, validate: valid))
        #expect(page.absoluteString == older)
        #expect(try site.nextLink(nil, from: page, pages: &pages, validate: valid) == nil)
        #expect(try site.nextLink(prev, from: page, pages: &pages, validate: valid) == nil)
        #expect(throws: ServiceTransportError.pagination) {
            try site.nextLink(header, from: page, pages: &pages, validate: valid)
        }
        let last = try #require(site.nextLink(prev + ",<?max_id=80>;REL=next", from: page,
                                              pages: &pages, validate: valid))
        #expect(last.absoluteString == home.absoluteString + "?max_id=80")
        for cursor in ["?max_id=100", "?max_id=50"] {
            #expect(throws: ServiceTransportError.pagination) {
                try site.next(cursor, from: last, pages: &pages, validate: valid)
            }
        }
    }

    @Test func maliciousLinksCannotSpendBudgetOrChangeRoute() throws {
        let site = try ServiceInstance(bound: instance, privateNetwork: false)
        let bookmarks = try site.endpoint.url(segments: ["api", "v1", "bookmarks"])
        var pages = ServicePagination(initial: bookmarks, maxPages: 2)
        let good = "<?max_id=24>; rel=next"
        for header in ["", good + ", " + good, good + ",", good + "; anchor=\"/admin\"",
                       good + "\r\nX: other", good + "; rel=prev", "<x>; title=\"a,b\"; rel=next",
                       "<?max_id=24>; rel=\"next", good + "s", "<x>; rel=next, <y>; rel=next"] {
            #expect(throws: ServiceTransportError.self) {
                try site.nextLink(header, from: bookmarks, pages: &pages, validate: valid)
            }
        }
        for href in ["https://social.example/instance/api/v1/bookmarks?max_id=24",
                     "https://other.example:8443/instance/api/v1/bookmarks?max_id=24", "//other.example/",
                     "/instance/api/v1/bookmarks/../bookmarks?max_id=24", "accounts?max_id=24",
                     "?max_id=24&max_id=12", "?max_id=24&%6Dax_id=25", "?max_id=%0A", "?max_id",
                     "?max_id=", "?malformed=%FF", "?token=24", "?key=23", "?x=ab;max_id=24"] {
            #expect(throws: ServiceTransportError.self) {
                try site.next(href, from: bookmarks, pages: &pages) { _ in true }
            }
        }
        #expect(throws: ServiceTransportError.pagination) {
            try site.next("?max_id=24&limit=500", from: bookmarks, pages: &pages, validate: valid)
        }
        let opaque = "<?cursor=ab%2Bc,d%3D>; rel=next"
        let result = try site.nextLink(opaque, from: bookmarks, pages: &pages) {
            $0 == [URLQueryItem(name: "cursor", value: "ab+c,d=")]
        }
        #expect(result?.absoluteString == bookmarks.absoluteString + "?cursor=ab%2Bc,d%3D")
    }
}
