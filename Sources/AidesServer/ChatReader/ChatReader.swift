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
    private var reading = ChatReading()
    private var meters: [ContextPurpose: ContextPlan.Meter] = [:]
    private var busy = false

    static func bind(gateway: OperationGateway, store: StateStore<ServerState>? = nil,
                     current: @escaping Current) async throws -> ChatReader {
        let initial = try await current()
        guard let grant = initial.approval else { throw Failure.unavailable }
        let window = try ChatReadAccess.resolve(grant, in: initial)
        // Never turn a restart into a fresh lookup allowance or replay a
        // provider response that the original host may already have used.
        guard initial.state.consumedLookups(for: window.request.taskID) == 0,
              !initial.state.context.calls.values.contains(where: { $0.taskID == window.request.taskID })
        else { throw Failure.changed }
        return ChatReader(window: window, gateway: gateway, store: store, current: current)
    }

    private init(window: ChatReadAccess.Window, gateway: OperationGateway, store: StateStore<ServerState>?,
                 current: @escaping Current) {
        self.store = store
        self.window = window
        self.gateway = gateway
        self.current = current
    }

    private func checked(_ snapshot: Snapshot, adding: ChatReadFrame.Account? = nil) throws {
        try ChatReadFrame.check(snapshot, window: window, prior: reading.receipts, adding: adding)
    }

    private func available() -> Bool {
        reading.receipts.last?.finished != true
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
        if meters[purpose] == nil {
            meters[purpose] = try ChatReadFrame.meter(purpose, window: window, state: snapshot.state)
        }
        let frame = try ChatReadFrame(purpose, window: window, reading: reading, meter: meters[purpose])
        try frame.plan.dependencies.validate(window.request, state: snapshot.state, registry: gateway.registry)
        return frame
    }

    func validate(_ plan: ContextPlan, in snapshot: Snapshot) throws {
        guard !busy else { throw Failure.changed }
        let frame = try ChatReadFrame(plan.purpose, window: window, reading: reading, meter: meters[plan.purpose])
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
        let stamp = try ChatReadFrame(.lookup, window: window, reading: reading, meter: meters[.lookup]).account(call)
        try checked(snapshot, adding: stamp)
        guard let issued = snapshot.state.context.calls[call.id], let start = issued.dispatchedAt,
              let end = issued.receivedAt, end >= start,
              end.timeIntervalSince(start) <= Double(LookupLimits.callDuration.components.seconds)
        else { throw Failure.exhausted }
        let updated = try await apply(call, stamp: stamp, in: snapshot.state)
        try checked(try await current(), adding: stamp)
        guard let receipt = updated.receipts.last else { throw Failure.exhausted }
        try Task.checkCancellation()
        reading = updated
        meters.removeAll()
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
        var base = reading
        base.preview = [:]
        base.previewWidth = nil
        let command = try? ChatReadCommand.parse(call.output.text, compact: window.usesCompactDirectory)
        func withoutNewText(_ result: ChatReadReceipt.Result) throws -> ChatReading {
            var copy = base
            copy.record(result, account: stamp, command: command, positions: [], hits: [], next: nil)
            return try copy.fitted(window, preserving: [])
        }
        guard let action = command else { return try withoutNewText(.invalid) }
        if action == .answer { return try withoutNewText(.answer) }
        let directory: Bool
        if case .browse = action { directory = true } else { directory = false }
        let selecting: Bool
        if case .answerUsing = action { selecting = true } else { selecting = false }
        let search: Bool
        if case .search = action { search = true } else { search = false }
        let gaps = Set(window.pairs.indices.filter { window.pairs[$0].gapBefore }.map { $0 + 1 })
        // A new read of an opened pair goes through the gateway again.
        // Answer selection may retain already validated, visible originals.
        var pages = selecting ? reading.originals : [:]
        func fetch(_ n: Int) async throws -> ChatReading.Text {
            try Task.checkCancellation()
            let pair = window.pairs[n-1]
            let user = try await gateway.readWorkspace(pair.user, caller: .run(window.request), in: state)
            try Task.checkCancellation()
            let assistant = try await gateway.readWorkspace(pair.assistant, caller: .run(window.request), in: state)
            return .init(user: user, assistant: assistant)
        }
        func load(_ needed: [Int]) async throws -> [Int: ChatReading.Text] {
            guard !needed.isEmpty else { return [:] }
            var result = [Int: ChatReading.Text]()
            if CurrentChatPositions.applies(window.request), let store {
                // Each gateway batch has its own I/O deadline. Never charge
                // a later page for earlier reads or time spent on the model.
                let batch = CheckedBatch(window, state, store)
                let size = 64
                for offset in stride(from: 0, to: needed.count, by: size) {
                    try Task.checkCancellation()
                    let positions = Array(needed[offset..<min(needed.count, offset + size)])
                    let page = try await gateway.readCurrentChat(batch, positions: positions,
                                                                 deadline: .now + LookupLimits.callDuration)
                    result.merge(page) { prior, _ in prior }
                }
                return result
            }
            for n in needed { result[n] = try await fetch(n) }
            return result
        }
        if case let .search(terms, start, _, _, _) = action {
            guard window.pairs.indices.contains(start - 1) else { return try withoutNewText(.invalid) }
            let keys = terms.map { Data($0.utf8) }
            if base.searchIndex?.terms != keys || (base.searchIndex?.start ?? Int.max) > start {
                let range = start...window.pairs.count
                let needed = range.filter { pages[$0] == nil }
                pages.merge(try await load(needed)) { prior, _ in prior }
                var matches = Set<Int>()
                for n in range {
                    try Task.checkCancellation()
                    guard let text = pages[n] else { throw Failure.changed }
                    if terms.contains(where: { term in
                        text.user.range(of: term, options: [.literal, .caseInsensitive]) != nil ||
                        text.assistant.range(of: term, options: [.literal, .caseInsensitive]) != nil
                    }) { matches.insert(n) }
                }
                base.searchIndex = .init(terms: keys, start: start, hits: matches)
            }
        }
        let picks: ChatReadCommand.Selection
        do {
            picks = try action.select(count: window.pairs.count, breaks: gaps, listed: reading.listed,
                                      opened: reading.opened, compact: window.usesCompactDirectory,
                                      matches: { n, _ in base.searchIndex?.hits.contains(n) == true })
        } catch is ChatReadCommand.Invalid { return try withoutNewText(.invalid) }
        guard !picks.groups.isEmpty else { return try withoutNewText(.empty) }
        let needed = Set(picks.groups.joined()).filter { pages[$0] == nil }.sorted()
        pages.merge(try await load(needed)) { prior, _ in prior }
        // The fit probe must only capture immutable values after all awaits.
        let frozen = base, loaded = pages, scope = window
        @Sendable func candidate(_ count: Int, width: Int? = nil, fold: Bool = true) throws -> ChatReading {
            let selected = Set(picks.groups.prefix(count).joined())
            let positions = selected.sorted()
            let hits = search ? Array(picks.starts.prefix(count)) : []
            let next = count < picks.groups.count ? picks.starts[count-1] + 1 : picks.nextStartAt
            var value = frozen
            if selecting {
                value.originals.removeAll()
                value.recency.removeAll()
            }
            value.previewWidth = width
            for n in positions {
                guard let pair = loaded[n] else { throw Failure.changed }
                if directory { value.preview[n] = pair }
                else { value.originals[n] = pair }
            }
            if !directory {
                value.recency.removeAll { selected.contains($0) }
                value.recency.append(contentsOf: positions)
            }
            value.record(selecting ? .answer : directory ? .directory : .originals,
                         account: stamp, command: action, positions: positions, hits: hits, next: next)
            return try value.fitted(scope, preserving: directory ? [] : selected, mayFold: fold)
        }
        // Shrink only a paged operation, at complete hit boundaries. A
        // requested range or an all-read either fits in full or stays out.
        if directory && window.usesCompactDirectory {
            // First try smaller previews without displacing any originals.
            if let page = try ChatDirectory.fit(count: picks.groups.count, build: {
                try candidate($0, width: $1, fold: false)
            }) { return page }
            do { return try candidate(1, width: ChatDirectory.minWidth) }
            catch Failure.tooLarge { return try withoutNewText(.tooLarge) }
        }
        do { return try candidate(picks.groups.count, fold: !directory) }
        catch Failure.tooLarge {
            guard directory || search else { return try withoutNewText(.tooLarge) }
            var low = 1, high = picks.groups.count - 1
            var best: ChatReading?
            while low <= high {
                try Task.checkCancellation()
                let mid = low + (high-low)/2
                do {
                    best = try candidate(mid, fold: !directory)
                    low = mid + 1
                } catch Failure.tooLarge { high = mid - 1 }
            }
            if let best { return best }
            if directory {
                do { return try candidate(1) } catch Failure.tooLarge {}
            }
            return try withoutNewText(.tooLarge)
        }
    }
}
