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

    /// Echo the currently resolved reference so clients can reject a switch
    /// between fetching the index and opening the passage.
    package let source: ContextCitation?

    package init(text: String, feed: Feed? = nil, source: ContextCitation? = nil) {
        self.source = source
        self.text = text
        self.feed = feed
    }
}

/// Only the server can associate an exact sentence with an authorized source.
/// A legacy trace supplies a list, never an inferred sentence association.
package struct ChatCitationTrace: Codable, Sendable {
    package let trace: ContextTrace
    package let anchors: [String: String]
    /// Every live pinned block, including derived tables, formulas and code.
    /// A pin permits display only. It never creates a sentence citation.
    package let displayPins: [String: String]?
    /// Owner of a currently readable source. This is a display projection,
    /// not a persisted trace field, a content locator or a grant.
    package let displayScopes: [String: ContextScope]?

    package init(trace: ContextTrace, anchors: [String: String], displayPins: [String: String]? = nil,
                 displayScopes: [String: ContextScope]? = nil) {
        self.trace = trace
        self.anchors = anchors
        self.displayPins = displayPins
        self.displayScopes = displayScopes
    }

    package init(from decoder: Decoder) throws {
        let keyed = try decoder.container(keyedBy: CodingKeys.self)
        if keyed.contains(.trace) {
            trace = try keyed.decode(ContextTrace.self, forKey: .trace)
            anchors = try keyed.decode([String: String].self, forKey: .anchors)
            displayPins = try keyed.decodeIfPresent([String: String].self, forKey: .displayPins)
            displayScopes = try keyed.decodeIfPresent([String: ContextScope].self, forKey: .displayScopes)
        } else {
            trace = try ContextTrace(from: decoder)
            anchors = [:]
            displayPins = nil
            displayScopes = nil
        }
    }
}
