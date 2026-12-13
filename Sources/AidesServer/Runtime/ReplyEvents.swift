import AidesCore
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
    private var text = ""

    mutating func begin(_ owner: AttemptToken, chatID: UUID, origin: UUID) {
        guard self.owner == nil else { return }
        self.owner = owner
        self.chatID = chatID
        self.origin = origin
    }

    mutating func openStream(_ owner: AttemptToken) -> UUID? {
        guard self.owner == owner else { return nil }
        text = ""
        generation += 1
        stream = stream == nil ? owner.attemptID : UUID()
        return stream
    }

    mutating func append(_ delta: String, owner: AttemptToken, stream: UUID) {
        guard self.owner == owner, self.stream == stream else { return }
        text += delta
    }

    mutating func end(_ owner: AttemptToken, status: WorkStatus) {
        guard self.owner == owner, status.isTerminal || status == .waiting else { return }
        self = Self()
    }

    var preview: ReplyPreview? {
        guard let owner, let chatID, let origin, let stream, !text.isEmpty else { return nil }
        return .init(id: owner.taskID, attemptID: stream, chatID: chatID, originMessageID: origin, text: text,
                     ownerAttemptID: owner.attemptID, streamGeneration: generation)
    }
}

/// Only committed transitions wake the state poller. Text is projected in
/// memory and consumed exclusively by reply-preview.
actor ReplyNotifications {
    private var events = ReplyEvents()
    private var owner: AttemptToken?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func begin(_ token: AttemptToken, chatID: UUID, origin: UUID) {
        guard owner == nil else { return }
        owner = token
        events.begin(token, chatID: chatID, origin: origin)
        wake()
    }

    func openStream(_ token: AttemptToken) throws -> UUID {
        guard let id = events.openStream(token) else { throw CancellationError() }
        return id
    }

    func append(_ text: String, owner: AttemptToken, stream: UUID) {
        guard !Task.isCancelled else { return }
        events.append(text, owner: owner, stream: stream)
    }

    func end(_ token: AttemptToken, status: WorkStatus) {
        guard owner == token, status.isTerminal || status == .waiting else { return }
        events.end(token, status: status)
        owner = nil
        wake()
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
            let current = events.preview
            if current?.attemptID != attemptID || (current?.text.utf8.count ?? 0) != byteCount || .now >= deadline {
                return ReplyPreviewUpdate(preview: current)
            }
            try await Task.sleep(for: current == nil ? .milliseconds(160) : .milliseconds(65))
        }
    }
}
