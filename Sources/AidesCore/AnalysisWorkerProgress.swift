import Foundation

/// A journal-safe snapshot. No model output, paths, document identifiers,
/// approvals or dispatch credentials can be carried by this projection.
public struct AnalysisWorkerProgress: Codable, Sendable, Equatable, Identifiable {
    /// Only host-defined instructions may name a job. Never persist a
    /// document title, source handle, model-suggested label or reasoning.
    public enum Assignment: String, Codable, Sendable {
        case tableReview, textReview, documentReview
    }

    package static let supportedCounts = 1...3
    public enum Stage: String, Codable, Sendable {
        case queued, analyzing, completed, failed, timedOut, cancelled
    }

    public let id: UUID
    public let ordinal: Int
    public let assignment: Assignment?
    public private(set) var stage: Stage
    public private(set) var started: Date?
    public private(set) var ended: Date?

    package init(ordinal: Int, assignment: Assignment = .documentReview) {
        id = UUID()
        self.ordinal = ordinal
        self.assignment = assignment
        stage = .queued
    }

    package mutating func start(at now: Date) {
        guard stage == .queued else { return }
        // AppJSON persists ISO 8601 seconds. Use the same precision in
        // memory so immutable timestamps compare equal after a ledger read.
        started = Self.timestamp(now)
        stage = .analyzing
    }

    package mutating func finish(_ status: Stage, at now: Date) {
        guard stage == .analyzing || (stage == .queued && status == .cancelled),
              status != .queued, status != .analyzing else { return }
        ended = max(started ?? Self.timestamp(now), Self.timestamp(now))
        stage = status
    }

    private static func timestamp(_ value: Date) -> Date {
        Date(timeIntervalSince1970: value.timeIntervalSince1970.rounded(.down))
    }

    package var isFinished: Bool { stage != .queued && stage != .analyzing }

    /// The runtime assigns one worker per approved source and executes
    /// serially. A cancelled parent may end jobs that never started.
    package static func valid(_ workers: [Self], status: WorkStatus) -> Bool {
        guard supportedCounts.contains(workers.count),
              Set(workers.map(\.id)).count == workers.count,
              workers.allSatisfy({ $0.assignment != nil }) ||
                (workers.count == 2 && workers.allSatisfy({ $0.assignment == nil })),
              status == .running || status == .waiting || status.isTerminal else { return false }
        var pending = false
        for (index, item) in workers.enumerated() {
            guard item.ordinal == index + 1 else { return false }
            switch item.stage {
            case .queued, .analyzing:
                guard status == .running, item.ended == nil,
                      item.stage == .queued ? item.started == nil : (!pending && item.started != nil) else { return false }
                pending = true
            case .cancelled:
                guard (status == .waiting || status == .failed || status == .cancelled),
                      let end = item.ended, item.started.map({ !pending && $0 <= end }) ?? true else { return false }
                pending = true
            case .completed, .failed, .timedOut:
                guard !pending, let start = item.started, let end = item.ended, start <= end else { return false }
            }
        }
        return true
    }

    /// One recorded edge per dispatch or result. An existing terminal
    /// snapshot can never be overwritten, restarted or counted twice.
    package static func advances(_ workers: [Self], from previous: [Self]?, phase: TaskPhase) -> Bool {
        guard valid(workers, status: .running), workers.allSatisfy({ $0.assignment != nil }) else { return false }
        guard let previous else { return phase == .searching && workers.allSatisfy { $0.stage == .queued } }
        guard workers.count == previous.count, valid(previous, status: .running),
              let index = previous.firstIndex(where: { !$0.isFinished }) else { return false }
        var expected = previous
        let next = workers[index]
        let required: TaskPhase
        if previous[index].stage == .queued, let start = next.started {
            expected[index].start(at: start)
            required = .searching
        } else if previous[index].stage == .analyzing, let end = next.ended {
            expected[index].finish(next.stage, at: end)
            required = next.stage == .completed ? (index == workers.count - 1 ? .ready : .verified) : .gap
        } else { return false }
        return phase == required && expected == workers
    }
}
