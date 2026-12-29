import Foundation

/// The journal carries no goals, receipts, source handles, credentials or model text.
public struct SubagentProgress: Codable, Equatable, Identifiable, Sendable {
    public enum Source: String, Codable, Sendable {
        case message, component, document, tasks, notes
    }

    public enum Stage: String, Codable, Sendable {
        case queued, running, completed, failed, timedOut, cancelled
    }

    package static let maximumCount = 3
    package static let maximumRounds = 2

    public let id: UUID
    public let ordinal: Int
    public let local: Bool
    public let source: Source
    public private(set) var round: Int
    public private(set) var stage: Stage
    public private(set) var started: Date?
    public private(set) var ended: Date?

    package init(id: UUID, ordinal: Int, local: Bool, source: Source) {
        self.id = id
        self.ordinal = ordinal
        self.local = local
        self.source = source
        round = 1
        stage = .queued
    }

    package var isFinished: Bool { stage != .queued && stage != .running }

    // Match AppJSON's timestamp precision on both sides of a journal read.
    private static func timestamp(_ now: Date) -> Date {
        Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
    }

    package mutating func start(at now: Date) {
        guard stage == .queued else { return }
        started = Self.timestamp(now)
        stage = .running
    }

    package mutating func finish(_ result: Stage, at now: Date) {
        guard stage == .running || (stage == .queued && result == .cancelled),
              result != .queued, result != .running else { return }
        let time = Self.timestamp(now)
        ended = max(started ?? time, time)
        stage = result
    }

    package mutating func followUp() {
        enqueueNextRound(after: .completed)
    }

    package mutating func continueReading() {
        enqueueNextRound(after: .running)
    }

    private mutating func enqueueNextRound(after expected: Stage) {
        guard stage == expected, round < Self.maximumRounds else { return }
        round += 1
        stage = .queued
        started = nil
        ended = nil
    }

    /// Assignment order is fixed. Dispatch and completion order are independent.
    package static func valid(_ items: [Self], status: WorkStatus) -> Bool {
        guard (1...maximumCount).contains(items.count), Set(items.map(\.id)).count == items.count,
              status == .running || status == .waiting || status.isTerminal else { return false }
        for (index, item) in items.enumerated() {
            guard item.ordinal == index + 1, (1...maximumRounds).contains(item.round),
                  item.local == items.first?.local else { return false }
            switch item.stage {
            case .queued, .running:
                guard status == .running, item.ended == nil,
                      (item.started == nil) == (item.stage == .queued) else { return false }
            case .cancelled:
                guard let end = item.ended, item.started.map({ $0 <= end }) ?? true else { return false }
            case .completed, .failed, .timedOut:
                guard let start = item.started, let end = item.ended, start <= end else { return false }
            }
        }
        return true
    }
}

package struct SubagentCancellation: Codable, Sendable {
    package let attemptID: UUID
    package let round: Int

    package init(attemptID: UUID, round: Int) {
        self.attemptID = attemptID
        self.round = round
    }
}
