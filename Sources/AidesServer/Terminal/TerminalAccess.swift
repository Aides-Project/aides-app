import Foundation

// Constructed for a single foreground turn. No handle is accepted over HTTP.
protocol TerminalAccess: Sendable {
    func start(command: String) async throws -> TerminalFrame
    func read(id: UUID) async throws -> TerminalFrame
    func write(id: UUID, input: String) async throws -> TerminalFrame
    func stop(id: UUID) async throws -> TerminalFrame
    func close() async
}

struct TerminalFrame: Sendable {
    let id: UUID
    let text: String
    let running: Bool
    let exitCode: Int32?
    let truncated: Bool
}

enum TerminalAccessError: Error, Sendable {
    case invalid, missing, busy, failed, closed
}
