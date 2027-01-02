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
    var starting = false
}

enum TerminalAccessError: Error, Sendable {
    case invalid, missing, busy, notStarted, failed, closed
}

extension TerminalAccess {
    /// A guard tick never launches a second process or consumes PTY output.
    func monitoredFrame(authorize: @escaping @Sendable () async throws -> Void,
                        operation: @escaping @Sendable () async throws -> TerminalFrame) async throws -> TerminalFrame {
        try await authorize()
        return try await withThrowingTaskGroup(of: TerminalFrame.self) { group in
            group.addTask { try await operation() }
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

/// A single launch and observation. Never emulate a timed launch by retrying
/// start or by discarding the first frame and issuing another tool call.
protocol TerminalLaunchWait: TerminalSessionControl {
    func start(command: String, directory: String?, columns: Int, rows: Int,
               waitSeconds: Int?) async throws -> TerminalFrame
}

/// Opt in only when the same observation can drain progress without resolving
/// on it. A launch followed by a polling loop cannot provide this guarantee.
protocol TerminalExitWait: TerminalLaunchWait {
    func start(command: String, directory: String?, columns: Int, rows: Int,
               waitSeconds: Int?, waitForExit: Bool) async throws -> TerminalFrame
    func read(id: UUID, waitSeconds: Int, waitForExit: Bool) async throws -> TerminalFrame
}

enum TerminalWait {
    // CJ numbers pass through Double. Reject ambiguous integers before an
    // operation can start instead of rounding a requested observation time.
    static let seconds = 0...((1 << 53) - 1)

    static func valid(_ duration: Int?, waitForExit: Bool) -> Bool {
        guard let duration else { return !waitForExit }
        return seconds.contains(duration) && (!waitForExit || duration > 0)
    }
}
