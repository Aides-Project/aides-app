import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RSSFeedTests {
    private func rss(_ items: String, _ address: String = "https://origin.test/feed") throws -> RSSFeed {
        let body = #"<rss version="2.0" xmlns:body="http://purl.org/rss/1.0/modules/content/"><channel>"# +
            items + "</channel></rss>"
        return try RSSFeed(Data(body.utf8), from:RSSSource(address))
    }

    @Test func exactResourceAndPublicQueriesOnly() throws {
        for address in ["https://origin.test/feed", "https://origin.test/", "https://origin.test:443/?feed=rss2",
                        "https://origin.test/v1/feed?channel_id=1234"] {
            let source = try RSSSource(address)
            #expect(source.url.absoluteString == address)
            #expect(source.endpoint.port == 443 && !source.endpoint.privateNetwork)
        }
        for invalid in ["http://origin.test/", "https://origin.test:1234/feed", "https://localhost/feed",
                        "https://127.0.0.1/feed", "https://user@origin.test/", "https://[::1]/feed",
                        "https://a.internal/feed", "https://origin.test/%2E%2e/secret",
                        "https://origin.test/%252e", "https://origin.test/feed#next",
                        "https://origin.test/?token=123", "https://origin.test/?%74oken=123",
                        "https://origin.test/?feed=a&feed=b", "https://origin.test/?id=http://other.test/"] {
            #expect(throws:ComponentAdapterError.denied) { try RSSSource(invalid) }
        }
    }

    @Test func articleIdentityIsScopedStableAndDeduplicated() throws {
        let one = """
        <item><guid>1</guid><title>Same</title><pubDate>Mon, 23 Dec 2024 13:30:00 +0800</pubDate>
          <link>https://NEWS.test:443/x?utm_source=test&amp;id=1#home</link>
          <description>Original</description></item>
        """
        let batch = one + """
        <item><guid>1</guid><title>Repost</title></item>
        <item><guid>2</guid><link>https://news.test/x?id=1</link><title>Same</title></item>
        <item><link>/two</link><title>Same</title><pubDate>23 Dec 2024 08:00:00</pubDate></item>
        <item><title>Same</title><description>Another</description></item>
        """
        let article = try rss(one).items[0]
        let revised = try rss(one.replacingOccurrences(of:"Original",with:"Revised")).items[0]
        #expect(article.id == revised.id && article.version != revised.version)
        #expect(article.id != (try rss(one, "https://origin.test/other").items[0].id))
        let result = try rss(batch)
        #expect(result.items.count == 3)
        #expect(Set(result.items.map(\.id)).count == 3)
        #expect(article.link == "https://news.test/x?id=1")
        #expect(article.date == "2024-12-23T05:30:00Z")
        #expect(result.items[1].date.isEmpty && result.items[1].link == "https://origin.test/two")
        #expect(result.items.map(\.id) == (try rss(batch).items.map(\.id)))
    }

    @Test func cdataHTMLAndUnsafeLinksDoNotBecomeActions() throws {
        let feed = try rss("""
        <item><title>Café</title><description>ignored</description>
        <body:encoded><![CDATA[<style>x</style><p>Hello <b>world</b></p>
        <script>alert(1)</script><form>secret</form><img src="https://pixel.test/p" onerror="secret">]]></body:encoded>
        <link>javascript:open()</link></item>
        <item><title>Two</title><link>https://news.test/?access_token=XYZ</link></item>
        <item><title>Three</title><link>https://169.254.169.254/</link></item>
        """)
        #expect(feed.items[0].text == "Hello world")
        #expect(feed.items.allSatisfy { $0.link.isEmpty })
    }

    @Test func titleOnlyReadersNeverReceiveDescriptionFallback() throws {
        let feed = try rss("<item><description>Private body</description></item>")
        #expect(feed.items.first?.title == "origin.test")
        #expect(feed.items.first?.text == "Private body")
    }

    @Test func atomHandlesNamespacesXHTMLAndRemoteBodies() throws {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:x="urn:other">
          <entry><x:title>Ignored</x:title><title type="html">&lt;em&gt;Title&lt;/em&gt;</title>
          <link rel="self" href="https://origin.test/self"/><link href="https://news.test/post"/>
          <published>2024-12-23T09:00:00.010+02:00</published>
          <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml">
          <p>A &amp; B</p><script>attack</script><img src="https://pixel.test/track"/></div></content></entry>
          <entry><title>More</title><summary>Short</summary><content src="https://other.test/full"/>
          <updated>2024-12-21T10:00:00Z</updated></entry>
        </feed>
        """
        let feed = try RSSFeed(Data(xml.utf8),from:RSSSource("https://origin.test/feed"))
        #expect(feed.items.count == 2)
        #expect(feed.items[0].link == "https://news.test/post")
        #expect(feed.items[0].title == "Title")
        #expect(feed.items[0].text == "A & B")
        #expect(feed.items[0].date == "2024-12-23T07:00:00Z")
        #expect(feed.items[1].text == "Short")
        #expect(feed.items[1].date == "2024-12-21T10:00:00Z")
    }

    @Test func rejectUnsafeOrMalformedXMLAndBoundWork() throws {
        let source = try RSSSource("https://origin.test/feed")
        let doc = #"<rss version="2.0"><channel/></rss>"#
        for input in ["<html>signin</html>", "<feed/>", "<rss/>", "<rss version=\"2.0\"></rss>", doc + doc,
                      #"<?xml version="1.0" encoding="UTF-7"?>"# + doc,
                      #"<!DOCTYPE rss [<!ENTITY x SYSTEM "https://private.test/">]>"# + doc,
                      #"<rss version="2.0"><channel><item></channel></rss>"#] {
            #expect(throws:ComponentAdapterError.invalid) { try RSSFeed(Data(input.utf8),from:source) }
        }
        #expect(throws:ComponentAdapterError.invalid) { try RSSFeed(Data([0,1,2]),from:source) }
        #expect(throws:ComponentAdapterError.limit) { try RSSFeed(Data(repeating:65,count:RSSFeed.limit+1),from:source) }
        #expect(throws:ComponentAdapterError.limit) { try rss(String(repeating:"<item/>",count:257)) }
        #expect(throws:ComponentAdapterError.limit) { try rss(String(repeating:"<a>",count:33)+String(repeating:"</a>",count:33)) }
        #expect(throws:ComponentAdapterError.limit) { try rss("<item><title>"+String(repeating:"x",count:4097)+"</title></item>") }
        #expect(try rss("").items.isEmpty)
        #expect(RSSFeed.clip("街道", 4) == "街")
    }
}
