import Foundation

/// On-demand native display only. Never part of a Message, tool response or sync event.
package struct CommandDisplay: Codable, Sendable, Identifiable {
    package enum Program: String, Codable, Sendable {
        case macCheck, linuxCheck, entries, location, physicalLocation
    }
    package enum Outcome: String, Codable, Sendable {
        case exited, timedOut, limit, cancelled, unavailable
    }

    package let id: UUID
    package let program: Program
    package let outcome: Outcome
    package let milliseconds: Int
    package let exitCode: Int32?
    package let output: String
    /// nil indicates a merged stream. An empty string means a separate empty stream.
    package let standardError: String?
    package let truncated: Bool
    package let redacted: Bool
    package let expiresAt: Date
    package let junit: JUnitReport?

    package init(id: UUID, program: Program, outcome: Outcome, milliseconds: Int, exitCode: Int32?,
                 output: String, standardError: String?, truncated: Bool, redacted: Bool,
                 expiresAt: Date, junit: JUnitReport?) {
        self.id = id
        self.program = program
        self.outcome = outcome
        self.milliseconds = milliseconds
        self.exitCode = exitCode
        self.output = output
        self.standardError = standardError
        self.truncated = truncated
        self.redacted = redacted
        self.expiresAt = expiresAt
        self.junit = junit
    }
}

package struct CommandDisplayRequest: Codable, Sendable {
    package enum Purpose: String, Codable, Sendable { case display, copy }
    package let chatID: UUID
    package let operationID: UUID?
    package let purpose: Purpose

    package init(chatID: UUID, operationID: UUID?, purpose: Purpose) {
        self.chatID = chatID
        self.operationID = operationID
        self.purpose = purpose
    }
}
