import Foundation

/// A read-only page of the host's logical document, never a provider payload.
/// No model instructions, tool arguments, source locators or access tokens
/// are part of the wire contract. A version identifies content, not authority.
package struct ChatContextDocument: Codable, Sendable, Equatable {
    package static let version = 1
    package let format: Int
    package let workspaceID: UUID
    package let chatID: UUID
    package let taskID: UUID
    package let originID: UUID
    package let modelID: UUID
    package let callID: UUID
    package let revision: UUID
    package let sentAt: Date
    /// Shortest remaining lifetime of a time-limited source on the host.
    /// Measure from the start of this read, including sleep and transit.
    package let validForMilliseconds: Int?
    /// One-based chronological position among the document-bearing calls.
    package let ordinal: Int
    package let earlier: UUID?
    package let later: UUID?
    /// Nil for the document, otherwise the zero-based summary section whose
    /// originals the user opened. Both views have independent page numbers.
    package let originals: Int?
    package let page: Int
    package let pageCount: Int
    package let sections: [Section]

    package struct Section: Codable, Sendable, Equatable, Identifiable {
        package enum Detail: String, Codable, Sendable {
            case windowUsage, toolMenu, runtime, toolResult, temporarySummary
        }
        package enum State: String, Codable, Sendable {
            case retained, available, unavailable, original
        }

        /// Section numbers survive pagination. Message IDs only link back
        /// to visible messages in the very same conversation.
        package let id: Int
        package let kind: ContextKind
        package let state: State
        package let detail: Detail?
        /// A missing body does not establish whether the model saw it.
        package let sentWhenUnavailable: Bool?
        package let role: MessageRole?
        package let messageID: UUID?
        package let date: Date?
        package let text: String?
        package let summarized: Bool
        package let hasOriginals: Bool
        package let continued: Bool

        package init(id: Int, kind: ContextKind, state: State, role: MessageRole? = nil,
                     messageID: UUID? = nil, date: Date? = nil, text: String? = nil,
                     summarized: Bool = false, hasOriginals: Bool = false, continued: Bool = false,
                     detail: Detail? = nil, sentWhenUnavailable: Bool? = nil) {
            self.id = id
            self.kind = kind
            self.state = state
            self.detail = detail
            self.sentWhenUnavailable = sentWhenUnavailable
            self.role = role
            self.messageID = messageID
            self.date = date
            self.text = text
            self.summarized = summarized
            self.hasOriginals = hasOriginals
            self.continued = continued
        }
    }

    package init(workspaceID: UUID, chatID: UUID, taskID: UUID, originID: UUID, modelID: UUID,
                 callID: UUID, revision: UUID, sentAt: Date, ordinal: Int, earlier: UUID? = nil,
                 later: UUID? = nil, originals: Int? = nil, page: Int = 0, pageCount: Int = 1,
                 sections: [Section], validForMilliseconds: Int? = nil) {
        format = Self.version
        self.workspaceID = workspaceID
        self.chatID = chatID
        self.taskID = taskID
        self.originID = originID
        self.modelID = modelID
        self.callID = callID
        self.revision = revision
        self.sentAt = sentAt
        self.validForMilliseconds = validForMilliseconds
        self.ordinal = ordinal
        self.earlier = earlier
        self.later = later
        self.originals = originals
        self.page = page
        self.pageCount = pageCount
        self.sections = sections
    }
}
