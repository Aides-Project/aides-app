import Foundation
import Testing
@testable import AidesCore

struct ComponentContentTests {
    @Test func onlyUnambiguousHTTPSLinks() throws {
        let raw = "https://News.Example.org:443/path?q=%E5%85%94%20a#item"
        let destination = try #require(ComponentDestination(raw))
        #expect(destination.domain == "news.example.org")
        #expect(destination.url.absoluteString == raw)
        for bad in ["aides://tools", "data:text/html,X", "http://example.org", "file:///x", "//example.org",
                    "https://127.0.0.1", "https://2130706433", "https://[::1]", "https://x.LOCALHOST",
                    "https://a.com@b.com", "https://a.com%40b.com", "https://a.com\\@b.com",
                    "https://a.com./", "https://a.com:8080", "https://a.com%2Fb.org/",
                    "https://a.com/%0d%0a", "https://a.com/%250a", "https://a.com/%5C",
                    "https://a.com/%E2%80%AE", "https://a.com/%", "https://a.com/%%", "https://a.com/%FF",
                    "https://a.com/\n", "https://a.com/a b", "https://а.com", "https://.a.com",
                    "https://a.com/" + String(repeating: "a",count: 2048)] {
            #expect(ComponentDestination(bad) == nil, "\(bad)")
        }
    }

    @Test func plainAndSingleLineHaveDifferentRules() {
        #expect(ComponentContentText.safe("👩‍💻\n你好"))
        #expect(!ComponentContentText.safe("👩‍💻\n你好", multiline: false))
        for spoof in ["\u{202e}", "\u{200f}", "\u{fffd}", "\0"] {
            #expect(!ComponentContentText.safe(spoof))
        }
    }
}
