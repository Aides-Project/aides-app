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
    /// Opaque lifetime of this exact capture, never an authorization.
    package let captureID: UUID?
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
                 expiresAt: Date, junit: JUnitReport?, captureID: UUID? = nil) {
        self.id = id
        self.captureID = captureID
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
    package enum Purpose: String, Codable, Sendable { case summary, display, copy, testCases }
    package let chatID: UUID
    package let operationID: UUID?
    package let purpose: Purpose
    package let captureID: UUID?
    package let context: CommandReadContext?

    package init(chatID: UUID, operationID: UUID?, purpose: Purpose, captureID: UUID? = nil,
                 context: CommandReadContext? = nil) {
        self.chatID = chatID
        self.operationID = operationID
        self.purpose = purpose
        self.captureID = captureID
        self.context = context
    }
}

/// Pin a read to the task revision the user is looking at. The operation
/// itself may have been verified in an earlier attempt of this same run.
package struct CommandReadContext: Codable, Equatable, Sendable {
    package let workspaceID: UUID
    package let origin: UUID
    package let attemptID: UUID?
    package let sequence: Int

    package init(workspaceID: UUID, origin: UUID, attemptID: UUID?, sequence: Int) {
        self.workspaceID = workspaceID
        self.origin = origin
        self.attemptID = attemptID
        self.sequence = sequence
    }

    package func matches(_ event: TaskProgress) -> Bool {
        workspaceID == event.workspaceID && origin == event.originMessageID &&
            attemptID == event.attemptID && sequence > 0 && sequence == event.sequence
    }
}
