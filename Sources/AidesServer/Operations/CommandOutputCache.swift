import AidesCore
import Foundation
import os

/// Short-lived native projections. A new workspace session has a new cache.
/// No raw bytes, paths, XML, process handles or deferred work go into this cache.
final class CommandOutputCache: Sendable {
    struct Record: Sendable {
        let task: UUID
        let fingerprint: String
        let attemptID: UUID?
        let digest: String?
        let display: CommandDisplay
        let deadline: ContinuousClock.Instant
    }

    private let rows = OSAllocatedUnfairLock(initialState: [UUID: Record]())
    static let lifetime = 300
    private static let capacity = 64

    /// Bind the boundary as well as both streams. Older and VM receipts
    /// with combined output retain their existing digest convention.
    static func digest(_ output: Data, standardError: Data?) -> String {
        guard let standardError else { return LocalImport.digest(output) }
        let frame = Data("Aides-stdio-v1:\(output.count):".utf8)
        return LocalImport.digest(frame + output + standardError)
    }

    func record(task: UUID, operation: UUID, fingerprint: String, program: CommandDisplay.Program,
                started: ContinuousClock.Instant, outcome: CommandDisplay.Outcome, code: Int32? = nil,
                output: Data = Data(), standardError: Data? = nil, attemptID: UUID? = nil) {
        let now = ContinuousClock.now
        let elapsed = started.duration(to: now).components
        let milliseconds = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        let project = program == .macCheck || program == .linuxCheck
        let complete = outcome == .exited && code != nil
        let report = project && complete ? JUnitReport.captured(output, exitCode: code) { label in
            CommandSnippet(Data(label.utf8)).text == label
        } : nil
        // XML may contain unrestricted labels and stack traces, even on
        // otherwise harmless lines. Only the structured report may show it.
        let hide = program == .physicalLocation || program == .location || (report?.status ?? .missing) != .missing
        let stdout = CommandSnippet(complete ? output : Data(), hidePath: hide)
        let stderr = CommandSnippet(complete ? standardError ?? Data() : Data())
        let display = CommandDisplay(id: operation, program: program, outcome: outcome,
            milliseconds: max(0, milliseconds), exitCode: code, output: stdout.text,
            standardError: standardError == nil ? nil : stderr.text, truncated: stdout.truncated || stderr.truncated,
            redacted: stdout.redacted || stderr.redacted, expiresAt: Date.now.addingTimeInterval(Double(Self.lifetime)),
            junit: report, captureID: UUID())
        let deadline = now + .seconds(Self.lifetime)
        let record = Record(task: task, fingerprint: fingerprint, attemptID: attemptID,
            digest: project && complete ? Self.digest(output, standardError: standardError) : nil, display: display, deadline: deadline)
        rows.withLock { records in
            if records.count >= Self.capacity, let oldest = records.min(by: { $0.value.deadline < $1.value.deadline }) {
                records[oldest.key] = nil
            }
            records[operation] = record
        }
        // Capture only the opaque key. A cancelled or disconnected caller cannot extend this lease.
        Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            self?.rows.withLock { records in
                if records[operation]?.deadline == deadline { records[operation] = nil }
            }
        }
    }

    func read(_ operation: UUID, task: UUID, fingerprint: String, now: Date) -> Record? {
        rows.withLock { records in
            guard let row = records[operation], row.task == task, row.fingerprint == fingerprint else { return nil }
            guard row.deadline > .now, row.display.expiresAt > now else {
                records[operation] = nil
                return nil
            }
            return row
        }
    }
}

struct ComponentCommandCapture: Sendable {
    let cache: CommandOutputCache
    let task: UUID
    let operation: UUID
    let fingerprint: String
    let program: CommandDisplay.Program

    func record(_ started: ContinuousClock.Instant, _ outcome: CommandDisplay.Outcome, code: Int32? = nil,
                stdout: Data = Data(), stderr: Data = Data()) {
        cache.record(task: task, operation: operation, fingerprint: fingerprint, program: program,
                     started: started, outcome: outcome, code: code, output: stdout, standardError: stderr)
    }
}
