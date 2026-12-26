import AidesCore
import Foundation

struct CanvasPeer: Hashable, Sendable {
    let device: UUID
    let credentialHash: String
}

struct CanvasOutput: Sendable {
    let receipt: CanvasSessionReceipt
    let frame: CanvasFrame
}

/// Stop and start may arrive on independent HTTP streams. Keep only opaque
/// request IDs for the retry window, never scripts, documents or input state.
struct CanvasCancellations {
    private struct Window {
        var attempts: [UUID: ContinuousClock.Instant] = [:]
        var latest: ContinuousClock.Instant
        var saturated = false
    }

    private var windows: [CanvasPeer: Window] = [:]
    private static let lifetime: Duration = .seconds(300)

    mutating func record(_ id: UUID, peer: CanvasPeer, now: ContinuousClock.Instant = .now) {
        windows = windows.filter { $0.value.latest > now }
        let expiry = now + Self.lifetime
        if windows[peer] == nil, windows.count >= 256,
           let oldest = windows.min(by: { $0.value.latest < $1.value.latest })?.key {
            windows[oldest] = nil
        }
        var window = windows[peer] ?? Window(latest: expiry)
        window.latest = expiry
        window.attempts = window.attempts.filter { $0.value > now }
        // A stop flood must not evict an earlier stop, or consume a different
        // device's capacity. Throttle this peer alone until the window expires.
        if window.attempts.count >= 256 && window.attempts[id] == nil {
            window.saturated = true
            window.attempts.removeAll()
        }
        if !window.saturated { window.attempts[id] = expiry }
        windows[peer] = window
    }

    func contains(_ id: UUID, peer: CanvasPeer, now: ContinuousClock.Instant = .now) -> Bool {
        guard let window = windows[peer], window.latest > now else { return false }
        return window.saturated || (window.attempts[id].map { $0 > now } ?? false)
    }
}

/// One registry per workspace server. Never persist a running context or
/// serialize the current state into a sync response. A paired device must
/// explicitly open a new session even for a work open on another Mac.
actor CanvasSessions {
    typealias Runner = @Sendable (CanvasInvocation) async throws -> CanvasFrame
    private let service: AidesService
    private let runner: Runner
    private let idle: Duration
    private var sessions: [UUID: Session] = [:]
    private var cancelled = CanvasCancellations()

    init(service: AidesService, idle: Duration = .seconds(300), runner: @escaping Runner = CanvasRunner.run) {
        self.service = service
        self.runner = runner
        self.idle = idle
    }

    private struct Scope: Sendable {
        let peer: CanvasPeer
        let start: CanvasSessionStart
        let record: ArtifactRecord
        let expiresAt: Date?

        func check(_ state: ServerState) throws {
            let access = start.access
            guard state.tokenOwners[peer.credentialHash] == peer.device,
                  access.purpose == .run, record.format == .canvas,
                  state.artifactDeadline(record) == expiresAt, expiresAt.map({ $0 > .now }) ?? true,
                  try state.requireArtifact(access, deviceID: peer.device) == record,
                  let presentation = access.owningMessage(in: state.app)?.presentation,
                  presentation.revision == start.presentationRevision,
                  presentation.blocks.contains(where: {
                      $0.id == start.blockID && $0.kind == "canvas" && $0.artifact == record.ref
                  }) else { throw ArtifactFileError.unavailable }
        }
    }

    private struct Session {
        let scope: Scope
        var deadline: ContinuousClock.Instant
        var document: CanvasDocument?
        var state: ComponentJSON?
        var sequence = 0
        var running: Task<CanvasFrame, Error>?
        var monitor: Task<Void, Never>?
        var timer: Task<Void, Never>?
    }

    deinit {
        for session in sessions.values {
            session.running?.cancel()
            session.monitor?.cancel()
            session.timer?.cancel()
        }
    }

    private func discard(_ id: UUID) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        session.running?.cancel()
        session.monitor?.cancel()
        session.timer?.cancel()
    }

    func stop(_ input: CanvasSessionStop, peer: CanvasPeer) {
        cancelled.record(input.attemptID, peer: peer)
        guard let id = sessions.first(where: {
            $0.value.scope.peer == peer && $0.value.scope.start.attemptID == input.attemptID
        })?.key else { return }
        discard(id)
    }

    private func monitor(_ id: UUID, scope: Scope) {
        // Subscribe before the initial check so a revocation racing startup
        // cannot fall between a snapshot and observer registration.
        sessions[id]?.monitor = Task { [weak self, store = service.store] in
            await store.observingWrites { [weak self] writes in
                do {
                    try scope.check(await store.snapshot())
                    for await _ in writes {
                        guard !Task.isCancelled else { return }
                        try scope.check(await store.snapshot())
                    }
                } catch {
                    await self?.discard(id)
                }
            }
        }
        sessions[id]?.timer = Task { [weak self] in
            while let delay = await self?.remaining(id) {
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    private func remaining(_ id: UUID) -> Duration? {
        guard let session = sessions[id] else { return nil }
        var delay = ContinuousClock.now.duration(to: session.deadline)
        if let expiry = session.scope.expiresAt {
            delay = min(delay, .seconds(min(30, expiry.timeIntervalSinceNow)))
        }
        guard delay > .zero else { discard(id); return nil }
        return delay
    }

    /// Also called after response encoding. A stop or revocation supersedes
    /// every late worker result, including an otherwise valid initial frame.
    func check(_ id: UUID, peer: CanvasPeer) async throws {
        let state = await service.store.snapshot()
        try Task.checkCancellation()
        guard let session = sessions[id], session.scope.peer == peer,
              remaining(id) != nil else { throw ArtifactFileError.unavailable }
        do { try session.scope.check(state) }
        catch { discard(id); throw error }
    }

    func start(_ start: CanvasSessionStart, peer: CanvasPeer) async throws -> CanvasOutput {
        let state = await service.store.snapshot()
        let record = try state.requireArtifact(start.access, deviceID: peer.device)
        let scope = Scope(peer: peer, start: start, record: record, expiresAt: state.artifactDeadline(record))
        try scope.check(state)
        // Reserve capacity before waiting on a possibly large read or runner.
        guard !cancelled.contains(start.attemptID, peer: peer),
              !sessions.values.contains(where: { $0.scope.peer == peer && $0.scope.start.attemptID == start.attemptID })
        else { throw ArtifactFileError.conflict }
        guard sessions.count < 8, sessions.values.lazy.filter({ $0.scope.peer.device == peer.device }).count < 2
        else { throw CanvasRunnerError.limit }
        let id = UUID()
        sessions[id] = Session(scope: scope, deadline: .now + idle)
        monitor(id, scope: scope)
        do {
            let source = try await service.authorizedArtifact(start.access, deviceID: peer.device)
            guard source.sha256 == record.sha256, source.format == .canvas else { throw ArtifactFileError.invalid }
            let document = try CanvasDocument.decode(source.data, validators: .standard)
            switch (document.snapshot.basis, record.source) {
            case (.example, .generated), (.verified, .document): break
            default: throw ArtifactFileError.unavailable
            }
            sessions[id]?.document = document
            return try await calculate(id, scope: scope, document: document, state: nil, event: nil)
        } catch {
            discard(id)
            throw error
        }
    }

    func event(_ input: CanvasSessionEvent, peer: CanvasPeer) async throws -> CanvasOutput {
        let id = input.sessionID
        guard let session = sessions[id], session.scope.peer == peer,
              session.scope.record.ref == input.reference, session.running == nil,
              let document = session.document, let state = session.state,
              input.event.sequence == session.sequence + 1 else { throw ArtifactFileError.unavailable }
        try document.work.validate(event: input.event, after: session.sequence)
        do {
            return try await calculate(id, scope: session.scope, document: document, state: state, event: input.event)
        } catch {
            discard(id)
            throw error
        }
    }

    private func calculate(_ id: UUID, scope: Scope, document: CanvasDocument, state: ComponentJSON?,
                           event: CanvasEvent?) async throws -> CanvasOutput {
        guard let previous = sessions[id]?.sequence else { throw ArtifactFileError.unavailable }
        // Reserve the single in-flight event before any suspension. The actor
        // stays available to stop/revoke while the isolated runner is active.
        let task = Task { [runner] in
            let invocation = try document.invocation(state: state, event: event, after: previous)
            try await check(id, peer: scope.peer)
            let frame = try await runner(invocation)
            try Task.checkCancellation()
            try frame.validate(for: document.work, validators: .standard)
            return frame
        }
        sessions[id]?.running = task
        let frame = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try await check(id, peer: scope.peer)
        let sequence = event?.sequence ?? 0
        sessions[id]?.running = nil
        sessions[id]?.state = frame.state
        sessions[id]?.sequence = sequence
        sessions[id]?.deadline = .now + idle
        return CanvasOutput(receipt: .init(sessionID: id, reference: scope.record.ref, sequence: sequence,
                                          expiresAt: scope.expiresAt), frame: frame)
    }
}
