import AidesCore
import AidesExecution
import Foundation

/// One host-owned instance per explicitly approved running attempt. This is
/// not a new gateway, an admission path or a provider client. The caller owns
/// dispatch and accounting. Recheck the issued frame at the actual handoff.
actor ChatReader {
    typealias Snapshot = ChatReadAccess.Snapshot
    typealias Failure = ChatReadAccess.Failure
    typealias Current = @Sendable () async throws -> Snapshot
    private let window: ChatReadAccess.Window
    private let current: Current
    private let gateway: OperationGateway
    private let store: StateStore<ServerState>?
    #if DEBUG
    @TaskLocal static var beforeReadingSide: (@Sendable (UUID) async throws -> Void)?
    #endif
    private let deadline: ContinuousClock.Instant
    private var reading = ChatReading()
    private var busy = false

    static func bind(gateway: OperationGateway, store: StateStore<ServerState>? = nil,
                     current: @escaping Current) async throws -> ChatReader {
        let initial = try await current()
        guard let grant = initial.approval else { throw Failure.unavailable }
        let window = try ChatReadAccess.resolve(grant, in: initial)
        // Never turn a restart into a fresh lookup allowance or replay a
        // provider response that the original host may already have used.
        guard initial.state.consumedLookups(for: window.request.taskID) == 0,
              !initial.state.context.calls.values.contains(where: { $0.taskID == window.request.taskID &&
                  ($0.purpose == .lookup || $0.purpose == .reply) }) else { throw Failure.changed }
        return ChatReader(window: window, gateway: gateway, store: store, current: current)
    }

    private init(window: ChatReadAccess.Window, gateway: OperationGateway, store: StateStore<ServerState>?,
                 current: @escaping Current) {
        self.store = store
        self.window = window
        self.gateway = gateway
        self.current = current
        deadline = .now.advanced(by: LookupLimits.attemptDuration)
    }

    private func checked(_ snapshot: Snapshot, adding: ChatReadFrame.Account? = nil) throws {
        try ChatReadFrame.check(snapshot, window: window, prior: reading.receipts, adding: adding)
    }

    private func available() -> Bool {
        LookupLimits.permitsCall(after: reading.receipts.count) &&
            LookupLimits.permitsRead(after: reading.receipts.count) &&
            reading.receipts.last?.result != .answer && ContinuousClock.now < deadline
    }

    /// An explicit lookup frame carries the menu. Merely constructing a
    /// frame never makes a model call; a reply can be issued immediately.
    func menu() async throws -> ChatReadFrame {
        try await handoff(.lookup)
    }

    func handoff(_ purpose: ContextPurpose) async throws -> ChatReadFrame {
        guard !busy else { throw Failure.changed }
        busy = true
        defer { busy = false }
        let snapshot = try await current()
        try checked(snapshot)
        if purpose == .lookup && !available() { throw Failure.exhausted }
        let frame = try ChatReadFrame(purpose, window: window, reading: reading, deadline: deadline)
        try frame.plan.dependencies.validate(window.request, state: snapshot.state, registry: gateway.registry)
        return frame
    }

    func validate(_ plan: ContextPlan, in snapshot: Snapshot) throws {
        guard !busy else { throw Failure.changed }
        let frame = try ChatReadFrame(plan.purpose, window: window, reading: reading, deadline: deadline)
        try frame.validate(plan, in: snapshot)
        try plan.dependencies.validate(window.request, state: snapshot.state, registry: gateway.registry)
    }

    /// Call only with the host's own accounted lookup result. No raw provider
    /// payload is accepted from a remote device. Invalid proposals consume the
    /// already issued model call, but never produce original-message citations.
    func read(_ call: CallResult) async throws -> ChatReadReceipt {
        guard !busy, available() else { throw Failure.exhausted }
        busy = true
        defer { busy = false }
        let snapshot = try await current()
        let stamp = try ChatReadFrame(.lookup, window: window, reading: reading, deadline: deadline).account(call)
        try checked(snapshot, adding: stamp)
        guard let issued = snapshot.state.context.calls[call.id], let start = issued.dispatchedAt,
              let end = issued.receivedAt, end >= start,
              end.timeIntervalSince(start) <= Double(LookupLimits.callDuration.components.seconds)
        else { throw Failure.exhausted }
        let updated = try await apply(call, stamp: stamp, in: snapshot.state)
        try checked(try await current(), adding: stamp)
        guard ContinuousClock.now < deadline, let receipt = updated.receipts.last else { throw Failure.exhausted }
        try Task.checkCancellation()
        reading = updated
        return receipt
    }

    struct CheckedBatch: Sendable {
        let window: ChatReadAccess.Window
        let state: ServerState
        let store: StateStore<ServerState>

        // Only after the paired call, selection, signatures and ledger
        // have been checked for this exact snapshot and running attempt.
        fileprivate init(_ window: ChatReadAccess.Window, _ state: ServerState, _ store: StateStore<ServerState>) {
            self.window = window
            self.state = state
            self.store = store
        }
    }

    private func apply(_ call: CallResult, stamp: ChatReadFrame.Account, in state: ServerState) async throws -> ChatReading {
        func record(_ result: ChatReadReceipt.Result, positions: [Int] = [], hits: [Int] = [],
                    next: Int? = nil) -> ChatReading {
            var candidate = reading
            candidate.preview = [:]
            candidate.previewWidth = nil
            candidate.receipts.append(.init(account: stamp, result: result,
                positions: positions, hits: hits, nextStartAt: next))
            return candidate
        }
        guard let action = try? ChatReadCommand.parse(call.output.text, compact: window.usesCompactDirectory)
        else { return record(.invalid) }
        if action == .answer { return record(.answer) }
        let directory: Bool
        if case .browse = action {
            guard LookupLimits.permitsCall(after: reading.receipts.count + 1) else { return record(.invalid) }
            directory = true
        } else { directory = false }
        let search: Bool
        if case .search = action { search = true } else { search = false }
        let gaps = Set(window.pairs.indices.filter { window.pairs[$0].gapBefore }.map { $0 + 1 })
        var pages = reading.originals
        func fetch(_ n: Int) async throws -> ChatReading.Text {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.exhausted }
            let pair = window.pairs[n-1]
            let user = try await gateway.readWorkspace(pair.user, caller: .run(window.request), in: state)
            let assistant = try await gateway.readWorkspace(pair.assistant, caller: .run(window.request), in: state)
            return .init(user: user, assistant: assistant)
        }
        func load(_ needed: [Int]) async throws -> [Int: ChatReading.Text] {
            guard !needed.isEmpty else { return [:] }
            if CurrentChatPositions.applies(window.request), let store {
                return try await gateway.readCurrentChat(CheckedBatch(window, state, store),
                                                         positions: needed, deadline: deadline)
            }
            var result = [Int: ChatReading.Text]()
            for n in needed { result[n] = try await fetch(n) }
            return result
        }
        if case let .search(_, start, _, _, _) = action {
            guard window.pairs.indices.contains(start - 1) else { return record(.invalid) }
            let needed = (start...window.pairs.count).filter { pages[$0] == nil }
            pages.merge(try await load(needed)) { prior, _ in prior }
        }
        let available = pages
        guard let picks = try? action.select(count: window.pairs.count, breaks: gaps, listed: reading.listed,
                                            opened: Set(reading.originals.keys), compact: window.usesCompactDirectory,
                                            matches: { position, terms in
            guard let text = available[position] else { return false }
            return terms.contains { term in
                text.user.range(of: term, options: [.literal, .caseInsensitive]) != nil ||
                text.assistant.range(of: term, options: [.literal, .caseInsensitive]) != nil
            }
        }) else { return record(.invalid) }
        guard !picks.groups.isEmpty else { return record(.empty) }
        let needed = Set(picks.groups.joined()).filter { pages[$0] == nil }.sorted()
        pages.merge(try await load(needed)) { prior, _ in prior }
        func candidate(_ count: Int, width: Int? = nil) throws -> ChatReading {
            let positions = Set(picks.groups.prefix(count).joined()).sorted()
            let hits = search ? Array(picks.starts.prefix(count)) : []
            let next = count < picks.groups.count ? picks.starts[count-1] + 1 : picks.nextStartAt
            var value = record(directory ? .directory : .originals, positions: positions, hits: hits, next: next)
            value.previewWidth = width
            for n in positions {
                if directory {
                    value.preview[n] = pages[n]
                    value.listed.insert(n)
                } else { value.originals[n] = pages[n] }
            }
            _ = try value.plan(.reply, window: window)
            if LookupLimits.permitsCall(after: value.receipts.count) {
                _ = try value.plan(.lookup, window: window)
            }
            return value
        }
        // Shrink only a paged operation, at complete hit boundaries. A
        // requested range or an all-read either fits in full or stays out.
        if directory && window.usesCompactDirectory {
            let page = try ChatDirectory.fit(count: picks.groups.count) { try candidate($0, width: $1) }
            return page ?? record(.tooLarge)
        }
        do { return try candidate(picks.groups.count) }
        catch Failure.tooLarge {
            guard directory || search else { return record(.tooLarge) }
            var low = 1, high = picks.groups.count - 1
            var best = record(.tooLarge)
            while low <= high {
                try Task.checkCancellation()
                let mid = low + (high-low)/2
                do {
                    best = try candidate(mid)
                    low = mid + 1
                } catch Failure.tooLarge { high = mid - 1 }
            }
            return best
        }
    }
}
