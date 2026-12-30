import Foundation

// Constructed for a single foreground turn. No handle is accepted over HTTP.
protocol TerminalAccess: Sendable {
    func start(command: String) async throws -> TerminalFrame
    func read(id: UUID) async throws -> TerminalFrame
    func read(id: UUID, waitSeconds: Int) async throws -> TerminalFrame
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

extension TerminalAccess {
    /// Race a single bounded read against loss of the original grant. A guard
    /// tick does not read the PTY or consume an additional model/action step.
    func monitoredRead(id: UUID, seconds: Int, authorize: @escaping @Sendable () async throws -> Void) async throws -> TerminalFrame {
        try await authorize()
        return try await withThrowingTaskGroup(of: TerminalFrame.self) { group in
            group.addTask { try await read(id: id, waitSeconds: seconds) }
            group.addTask {
                while true {
                    try await Task.sleep(for: .milliseconds(100))
                    try await authorize()
                }
            }
            defer { group.cancelAll() }
            guard let frame = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            try await authorize()
            return frame
        }
    }
}

/// Additional PTY operations are only advertised to v2 turns with a capable
/// runtime. Every handle names a process created privately by this attempt.
protocol TerminalSessionControl: TerminalAccess {
    func start(command: String, directory: String?, columns: Int, rows: Int) async throws -> TerminalFrame
    func resize(id: UUID, columns: Int, rows: Int) async throws
    func scrollback(id: UUID, offset: Int?) async throws -> TerminalScrollback
    func retainedIDs() async -> Set<UUID>
}
