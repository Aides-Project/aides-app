import AidesCore
import Foundation

/// Recovery can reuse an already-authorized Git read within this live turn
/// only. Never persist a diff in the excerpt journal or regenerate a card.
struct GitChatPreview: Sendable {
    let location: SourceLocation
    let excerpt: String
    let stamp: String
    let pin: GitChatPin
    let expires: Date
    let attempt: UUID

    func validate(request: ContextRequest, operation: ComponentContextRead, state: ServerState) throws {
        guard expires > .now, location.id == operation.binding.id, location.version == operation.binding.version,
              stamp == (try state.actionStamp(request)) else { throw CheckpointError() }
        try pin.validate(request: request, operation: operation, state: state)
    }

    /// One timer per live task. Replacing an excerpt must never let the
    /// preceding timer delete a newly verified preview or its pending card.
    static func expire(task: UUID, in state: inout ServerState, now: Date) -> Date? {
        guard var previews = state.context.gitPreviews[task] else { return nil }
        var expired = [UUID: Set<SourceLocation>]()
        for (key, preview) in previews where preview.expires <= now {
            expired[preview.attempt, default: []].insert(preview.location)
            previews[key] = nil
        }
        for preview in previews.values { expired[preview.attempt]?.remove(preview.location) }
        state.context.pendingChatCards[task]?.removeAll {
            $0.gitPin != nil && expired[$0.attempt]?.contains($0.source) == true
        }
        state.context.gitPreviews[task] = previews.isEmpty ? nil : previews
        return previews.values.lazy.map(\.expires).min()
    }
}

extension GitChatPin {
    func savePreview(_ excerpt: String, request: ContextRequest, binding: ComponentBinding, key: String,
                     location: SourceLocation, store: StateStore<ServerState>) async throws {
        let task = request.taskID
        let expires = Date.now.addingTimeInterval(300)
        let first = try await store.update { state in
            _ = try Policy().scope(for: request, in: state)
            guard location.id == binding.id, location.version == binding.version,
                  location.position.hasSuffix("/" + digest), request.basis?.target.provider.isLocal == true,
                  let attempt = request.attemptID, state.context.requests[task]?.attemptID == attempt,
                  request.permitsContinuedPlanning || (state.context.gitPreviews[task]?.count ?? 0) < 32
            else { throw ComponentAdapterError.denied }
            let first = state.context.gitPreviews[task] == nil
            state.context.gitPreviews[task, default: [:]][key] = try GitChatPreview(location: location, excerpt: excerpt,
                stamp: state.actionStamp(request), pin: self, expires: expires, attempt: attempt)
            return first
        }
        guard first else { return }
        // Do not retain the initiating turn's task-local context while asleep.
        Task.detached { [weak store] in
            var deadline = expires
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
                guard let store, await store.snapshot().context.gitPreviews[task] != nil,
                      let next = try? await store.update({ state in
                          GitChatPreview.expire(task: task, in: &state, now: .now)
                      }) else { return }
                deadline = next
            }
        }
    }
}
