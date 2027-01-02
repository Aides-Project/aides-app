import Foundation

/// One transport slice of the saved conversation. The desktop publishes
/// only the complete revision. An empty document still has one response.
package struct ChatCurrentContext: Codable, Sendable, Equatable {
    package static let version = 1
    package let format: Int
    package let workspaceID: UUID
    package let chatID: UUID
    package let modelID: UUID?
    package let revision: UUID
    package let page: Int
    package let pageCount: Int
    package let sections: [Section]

    package struct Section: Codable, Sendable, Equatable {
        /// nil identifies the saved summary in place of its original pair.
        package let role: MessageRole?
        package fileprivate(set) var text: String
        package let continued: Bool

        package init(role: MessageRole?, text: String, continued: Bool = false) {
            self.role = role
            self.text = text
            self.continued = continued
        }
    }

    package init(workspaceID: UUID, chatID: UUID, modelID: UUID?, revision: UUID,
                 page: Int = 0, pageCount: Int = 1, sections: [Section]) {
        format = Self.version
        self.workspaceID = workspaceID
        self.chatID = chatID
        self.modelID = modelID
        self.revision = revision
        self.page = page
        self.pageCount = pageCount
        self.sections = sections
    }

    private enum Invalid: Error { case document }

    /// Never sort or silently discard a repeated response. Two different
    /// entries can contain identical text, including adjacent summaries.
    package static func joined(_ pages: [Self]) throws -> [Section] {
        guard let first = pages.first, pages.count == first.pageCount else { throw Invalid.document }
        var result = [Section]()
        for (index, part) in pages.enumerated() {
            try Task.checkCancellation()
            guard part.format == version, part.workspaceID == first.workspaceID,
                  part.chatID == first.chatID, part.modelID == first.modelID,
                  part.revision == first.revision, part.page == index, part.pageCount == pages.count,
                  pages.count == 1 || !part.sections.isEmpty else { throw Invalid.document }
            for (position, section) in part.sections.enumerated() {
                guard section.role != .system else { throw Invalid.document }
                if section.continued {
                    guard position == 0, !section.text.isEmpty, let last = result.indices.last,
                          !result[last].text.isEmpty, result[last].role == section.role else { throw Invalid.document }
                    result[last].text.append(section.text)
                } else {
                    result.append(section)
                }
            }
        }
        return result
    }
}
