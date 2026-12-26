import Foundation

/// A journal-safe snapshot. No model output, paths, document identifiers,
/// approvals or dispatch credentials can be carried by this projection.
public struct AnalysisWorkerProgress: Codable, Sendable, Equatable, Identifiable {
    public enum Stage: String, Codable, Sendable {
        case queued, analyzing, completed, failed, timedOut, cancelled
    }

    public let id: UUID
    public let ordinal: Int
    public private(set) var stage: Stage
    public private(set) var started: Date?
    public private(set) var ended: Date?

    package init(ordinal: Int) {
        id = UUID()
        self.ordinal = ordinal
        stage = .queued
    }

    package mutating func start(at now: Date) {
        guard stage == .queued else { return }
        started = now
        stage = .analyzing
    }

    package mutating func finish(_ status: Stage, at now: Date) {
        guard stage == .analyzing || (stage == .queued && status == .cancelled),
              status != .queued, status != .analyzing else { return }
        ended = max(started ?? now, now)
        stage = status
    }
}
