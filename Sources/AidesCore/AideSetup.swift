import Foundation

/// Confirm exactly the chat receiver the user selected. This creates a room,
/// not a message submission or authorization for any remote work.
package struct AideSetup: Codable, Equatable, Sendable {
    package static let defaultName = "Aide"
    package static let maximumNameLength = 60

    package let workspaceID: UUID
    package let expectedRoute: ChatModelRoute
    package let name: String
    package let language: String

    package init(workspaceID: UUID, expectedRoute: ChatModelRoute, name: String, language: String) {
        self.workspaceID = workspaceID
        self.expectedRoute = expectedRoute
        self.name = name
        self.language = language
    }

    package static func validName(_ name: String) -> Bool {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count <= maximumNameLength && text.utf8.count <= maximumNameLength * 8 &&
            text.unicodeScalars.contains {
                !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace
            } &&
            !name.unicodeScalars.contains { $0.properties.isBidiControl || $0.properties.generalCategory == .control ||
                CharacterSet.newlines.contains($0) }
    }
}
