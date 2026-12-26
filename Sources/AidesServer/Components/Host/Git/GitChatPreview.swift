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

    func validate(request: ContextRequest, operation: ComponentContextRead, state: ServerState) throws {
        guard expires > .now, location.id == operation.binding.id, location.version == operation.binding.version,
              stamp == (try state.actionStamp(request)) else { throw CheckpointError() }
        try pin.validate(request: request, operation: operation, state: state)
    }
}

extension GitChatPin {
    func savePreview(_ excerpt: String, request: ContextRequest, binding: ComponentBinding, key: String,
                     location: SourceLocation, store: StateStore<ServerState>) async throws {
        let task = request.taskID
        let attempt = request.attemptID
        let expires = Date.now.addingTimeInterval(300)
        try await store.update { state in
            _ = try Policy().scope(for: request, in: state)
            guard location.id == binding.id, location.version == binding.version,
                  location.position.hasSuffix("/" + digest), request.basis?.target.provider.isLocal == true,
                  state.context.requests[task]?.attemptID == request.attemptID,
                  (state.context.gitPreviews[task]?.count ?? 0) < 32 else { throw ComponentAdapterError.denied }
            state.context.gitPreviews[task, default: [:]][key] = try GitChatPreview(location: location, excerpt: excerpt,
                stamp: state.actionStamp(request), pin: self, expires: expires)
        }
        Task { [weak store] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            guard let store, await store.snapshot().context.gitPreviews[task]?[key]?.expires == expires else { return }
            try? await store.update { state in
                guard state.context.gitPreviews[task]?[key]?.expires == expires else { return }
                state.context.gitPreviews[task]?[key] = nil
                // A pending card is created just after its preview and
                // might otherwise outlive this cleanup by a few milliseconds.
                state.context.pendingChatCards[task]?.removeAll {
                    $0.gitPin != nil && $0.source == location && $0.attempt == attempt
                }
                if state.context.gitPreviews[task]?.isEmpty == true { state.context.gitPreviews[task] = nil }
            }
        }
    }
}
