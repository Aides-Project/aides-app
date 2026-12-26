import Foundation

/// Opt-in response to a user opening a source. Older hosts return only text.
/// Web metadata is volatile and never part of the message or trace.
package struct ChatSourceEvidence: Codable, Sendable {
    package struct Article: Codable, Sendable, Equatable {
        package let title: String
        package let domain: String
        package let published: Date?

        package init(title: String, domain: String, published: Date?) {
            self.title = title
            self.domain = domain
            self.published = published
        }
    }

    package struct Feed: Codable, Sendable {
        package let domain: String
        package let articles: [Article]
        package let expires: Date

        package init(domain: String, articles: [Article], expires: Date) {
            self.domain = domain
            self.articles = articles
            self.expires = expires
        }
    }

    package let text: String
    package let feed: Feed?

    package init(text: String, feed: Feed? = nil) {
        self.text = text
        self.feed = feed
    }
}
