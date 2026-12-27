import AidesCore
import AidesExecution
import Foundation

struct AttemptToken: Sendable, Hashable {
    let workspaceID: UUID
    let taskID: UUID
    let attemptID: UUID
}

/// One attempt's volatile projection. The existing wire cursor identifies a
/// stream, so a template retry with the same byte count also invalidates it.
struct ReplyEvents: Sendable {
    private var owner: AttemptToken?
    private var chatID: UUID?
    private var origin: UUID?
    private var stream: UUID?
    private var generation = 0
    private var steeringSequence = 0
    private var text = ""
    private var filter: PresentationStreamFilter?
    private var bytesRemaining = 0
    private var replacesDraft = false

    mutating func begin(_ owner: AttemptToken, chatID: UUID, origin: UUID) {
        guard self.owner == nil else { return }
        self.owner = owner
        self.chatID = chatID
        self.origin = origin
    }

    mutating func openStream(_ owner: AttemptToken, previewsText: Bool = true, steeringSequence: Int = 0) -> UUID? {
        guard self.owner == owner else { return nil }
        replacesDraft = replacesDraft || !text.isEmpty
        text = ""
        filter = previewsText && steeringSequence >= self.steeringSequence ? PresentationStreamFilter() : nil
        self.steeringSequence = max(steeringSequence, self.steeringSequence)
        bytesRemaining = MessagePresentationLimits.maxBytes
        generation += 1
        stream = stream == nil ? owner.attemptID : UUID()
        return stream
    }

    /// Retire only the obsolete preview. The worker still owns the
    /// in-flight result and must account for it exactly once.
    mutating func supersede(_ token: AttemptToken, through sequence: Int) -> Bool {
        guard token == owner, stream != nil, sequence > steeringSequence else { return false }
        return openStream(token, previewsText: false, steeringSequence: sequence) != nil
    }

    @discardableResult
    mutating func append(_ delta: String, owner: AttemptToken, stream: UUID) -> Bool {
        guard self.owner == owner, self.stream == stream, filter != nil, !delta.isEmpty else { return false }
        // Count even withheld bytes. Never resume a truncated stream at a later chunk.
        guard delta.utf8.count <= bytesRemaining else {
            filter = nil
            return false
        }
        bytesRemaining -= delta.utf8.count
        guard let safe = filter?.append(delta), !safe.isEmpty else { return false }
        text += safe
        return true
    }

    mutating func end(_ owner: AttemptToken, status: WorkStatus) {
        guard self.owner == owner, status.isTerminal || status == .waiting else { return }
        self = Self()
    }

    var preview: ReplyPreview? { text.isEmpty ? nil : cursor }

    // A nil poll result leaves the last draft visible until a durable transition.
    // Template retries have no such transition. Send an empty replacement with
    // the new generation so even a retry with no text clears the old draft.
    var cursor: ReplyPreview? {
        guard let owner, let chatID, let origin, let stream, replacesDraft || !text.isEmpty else { return nil }
        return .init(id: owner.taskID, attemptID: stream, chatID: chatID, originMessageID: origin, text: text,
                     ownerAttemptID: owner.attemptID, streamGeneration: generation,
                     steeringSequence: steeringSequence == 0 ? nil : steeringSequence)
    }
}

/// Only committed transitions wake the state poller. Text is projected in
/// memory and consumed exclusively by reply-preview.
actor ReplyNotifications {
    private var events = ReplyEvents()
    private var localDraft: LocalReplyDraft?
    private var owner: AttemptToken?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var firstTextWaits: [UUID: Task<Void, Error>] = [:]

    var waitingForFirstText: Int { firstTextWaits.count }

    func begin(_ token: AttemptToken, chatID: UUID, origin: UUID) {
        guard owner == nil else { return }
        owner = token
        events.begin(token, chatID: chatID, origin: origin)
        wake()
    }

    func supersede(_ token: AttemptToken, through sequence: Int) {
        guard events.supersede(token, through: sequence) else { return }
        // The runtime supplies a draft only for a replaceable local reply.
        // Its worker may still be generating before the first preview.
        localDraft?.supersede()
        localDraft = nil
        wakeFirstText()
        wake()
    }

    func openStream(_ token: AttemptToken, previewsText: Bool = true, steeringSequence: Int = 0,
                    localDraft: LocalReplyDraft? = nil) throws -> UUID {
        guard let id = events.openStream(token, previewsText: previewsText, steeringSequence: steeringSequence)
        else { throw CancellationError() }
        self.localDraft = localDraft
        if events.cursor != nil { wakeFirstText() } // empty replacement for a prior draft
        return id
    }

    @discardableResult
    func append(_ text: String, owner: AttemptToken, stream: UUID) -> Bool {
        guard !Task.isCancelled, events.append(text, owner: owner, stream: stream) else { return false }
        wakeFirstText()
        return true
    }

    func end(_ token: AttemptToken, status: WorkStatus) {
        guard owner == token, status.isTerminal || status == .waiting else { return }
        if events.cursor != nil { wakeFirstText() }
        events.end(token, status: status)
        localDraft = nil
        owner = nil
        wake()
    }

    private func wakeFirstText() {
        guard !firstTextWaits.isEmpty else { return }
        for timer in firstTextWaits.values { timer.cancel() }
        firstTextWaits.removeAll()
    }

    private func wake() {
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    // Other workspace edits continue to use the existing 150 ms polling interval.
    func waitForTransition() async {
        let key = UUID()
        await withCheckedContinuation { continuation in
            waiters[key] = continuation
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                waiters.removeValue(forKey: key)?.resume()
            }
        }
    }

    func preview(after attemptID: UUID?, byteCount: Int) async throws -> ReplyPreviewUpdate {
        let deadline = ContinuousClock.now + .seconds(12)
        while true {
            try Task.checkCancellation()
            let current = events.cursor
            if current?.attemptID != attemptID || (current?.text.utf8.count ?? 0) != byteCount || .now >= deadline {
                return ReplyPreviewUpdate(preview: current)
            }
            if current?.text.isEmpty == false {
                // Keep batching subsequent chunks rather than waking on every token.
                try await Task.sleep(for: .milliseconds(65))
            } else {
                // Register before yielding. The timer carries no preview; on a
                // wake, recheck the current cursor and generation on this actor.
                let key = UUID()
                let timer = Task { try await Task.sleep(until: deadline, clock: .continuous) }
                firstTextWaits[key] = timer
                await withTaskCancellationHandler {
                    _ = await timer.result
                } onCancel: {
                    timer.cancel()
                }
                firstTextWaits[key] = nil
            }
        }
    }
}
