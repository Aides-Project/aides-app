import Foundation

/// The journal carries no goals, receipts, source handles, credentials or model text.
public struct SubagentProgress: Codable, Equatable, Identifiable, Sendable {
    public enum Source: String, Codable, Sendable {
        case message, component, document, tasks, notes
    }

    public enum Stage: String, Codable, Sendable {
        case queued, running, completed, failed, timedOut, cancelled
    }

    public enum Continuation: String, Codable, Sendable { case page, followUp }
    public enum Failure: String, Codable, Sendable { case unverified, missingSource, request }

    // Compatibility limits of the original, non-resumable protocol.
    package static let maximumCount = 3
    package static let maximumRounds = 2

    public let id: UUID
    public let ordinal: Int
    public let local: Bool
    public let source: Source
    public let sourceOrdinal: Int?
    public private(set) var continuation: Continuation?
    public private(set) var failure: Failure?
    public private(set) var sentToCloud: Bool?
    public private(set) var round: Int
    public private(set) var stage: Stage
    public private(set) var started: Date?
    public private(set) var ended: Date?
    /// Cumulative dispatched calls for this worker, including reviews. Missing
    /// token counts mean the provider has not confirmed the whole amount.
    public private(set) var modelCalls: Int?
    public private(set) var inputTokens: Int?
    public private(set) var outputTokens: Int?
    private let version: Int?
    package var continuing: Bool { version == 2 }

    package init(id: UUID, ordinal: Int, local: Bool, source: Source, sourceOrdinal: Int? = nil,
                 continuing: Bool = false) {
        self.id = id
        self.ordinal = ordinal
        self.local = local
        self.source = source
        self.sourceOrdinal = sourceOrdinal
        version = continuing ? 2 : nil
        modelCalls = continuing ? 0 : nil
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

    package mutating func finish(_ result: Stage, at now: Date,
                                 failure: Failure? = nil, sentToCloud: Bool = false) {
        guard stage == .running || (stage == .queued && result == .cancelled),
              result != .queued, result != .running else { return }
        let time = Self.timestamp(now)
        ended = max(started ?? time, time)
        self.failure = result == .failed ? failure : nil
        self.sentToCloud = !local && sentToCloud && stage == .running && result == .cancelled ? true : nil
        stage = result
    }

    package mutating func followUp() {
        enqueueNextRound(after: .completed)
    }

    /// The private receipt ledger, not the display row, attests to the
    /// failed handoff and enforces the single correction for this worker.
    package mutating func correct() {
        guard continuing, failure == .unverified else { return }
        enqueueNextRound(after: .failed)
    }

    package mutating func continueReading() {
        enqueueNextRound(after: .running)
    }

    private mutating func enqueueNextRound(after expected: Stage) {
        guard stage == expected, round < Int.max, continuing || round < Self.maximumRounds else { return }
        continuation = expected == .running ? .page : .followUp
        round += 1
        stage = .queued
        failure = nil
        started = nil
        ended = nil
    }

    package mutating func account(modelCalls: Int, inputTokens: Int?, outputTokens: Int?) {
        guard continuing else { return }
        self.modelCalls = modelCalls
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }

    /// The server may only invoke this after checking that no handoff for
    /// this round exists. An explicit stop or a completion stays terminal.
    package mutating func requeueUndispatched() {
        guard continuing, stage == .running else { return }
        stage = .queued
        started = nil
    }

    /// Assignment order is fixed. Dispatch and completion order are independent.
    package static func valid(_ items: [Self], status: WorkStatus) -> Bool {
        guard let first = items.first, first.continuing || items.count <= maximumCount,
              Set(items.map(\.id)).count == items.count,
              status == .running || status == .waiting || status.isTerminal else { return false }
        for (index, item) in items.enumerated() {
            guard item.ordinal == index + 1, item.round >= 1, item.version == first.version,
                  item.local == first.local, item.failure == nil || item.stage == .failed,
                  item.continuation == nil || item.round > 1,
                  item.sentToCloud == nil || (item.stage == .cancelled && !item.local && item.started != nil)
            else { return false }
            if item.continuing {
                guard let calls = item.modelCalls, calls >= 0,
                      (item.round == 1) == (item.continuation == nil),
                      (item.inputTokens ?? 0) >= 0, (item.outputTokens ?? 0) >= 0,
                      calls > 0 || (item.inputTokens == nil && item.outputTokens == nil) else { return false }
            } else {
                guard item.version == nil, item.round <= maximumRounds,
                      item.modelCalls == nil, item.inputTokens == nil, item.outputTokens == nil
                else { return false }
            }
            if let index = item.sourceOrdinal {
                guard item.source == .document || item.source == .message, (1...64).contains(index) else { return false }
            }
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
