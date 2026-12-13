import AidesCore
import Foundation

/// The two long polls share the lifetime of one verified connection. A revision
/// or preview cursor has meaning only inside that connection, even on re-pair.
@MainActor
final class WorkspaceSubscriptions {
    enum Update {
        case snapshot(AppState)
        case draft(ReplyPreview)
        case interrupted
        case revoked
    }

    @MainActor struct Source {
        let state: (Int?) async throws -> AppState
        let preview: (ReplyPreview?) async throws -> ReplyPreviewUpdate

        static func server(_ client: ServerClient) -> Source {
            Source(state: { revision in
                guard let revision else { return try await client.get(["state"]) }
                return try await client.get(["events"], query: [
                    URLQueryItem(name: "after", value: String(revision))
                ])
            }, preview: { previous in
                let query = previous.map {
                    [URLQueryItem(name: "after", value: $0.attemptID.uuidString),
                     URLQueryItem(name: "bytes", value: String($0.text.utf8.count))]
                } ?? []
                return try await client.get(["reply-preview"], query: query)
            })
        }
    }

    private var generation = UUID()
    private var polling: Task<Void, Never>?

    func stop() {
        generation = UUID()
        polling?.cancel()
        polling = nil
    }

    @discardableResult
    func start(
        using source: Source, revision: @escaping () -> Int?,
        receive: @escaping (Update) -> Void
    ) -> Task<Void, Never> {
        stop()
        let session = Session(source: source, revision: revision, receive: receive,
                              current: { [weak self, generation] in self?.generation == generation && !Task.isCancelled })
        let task = Task {
            async let states: Void = session.pollState()
            async let drafts: Void = session.pollDrafts()
            _ = await (states, drafts)
        }
        polling = task
        return task
    }

    @MainActor private struct Session {
        let source: Source
        let revision: () -> Int?
        let receive: (Update) -> Void
        let current: () -> Bool

        func pollState() async {
            var supportsEvents = true
            while current(), let after = revision() {
                do {
                    let next = try await source.state(supportsEvents ? after : nil)
                    guard current() else { return }
                    if let latest = revision(), next.revision >= latest { receive(.snapshot(next)) }
                    if next.revision <= after || !supportsEvents { try await Task.sleep(for: .seconds(1)) }
                } catch ServerError.response(404, _) where supportsEvents {
                    supportsEvents = false
                } catch {
                    guard current() else { return }
                    if (error as? ServerError)?.isUnauthorized == true {
                        receive(.revoked)
                        return
                    }
                    receive(.interrupted)
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }

        func pollDrafts() async {
            var cursor: ReplyPreview?
            while current() {
                do {
                    let update = try await source.preview(cursor)
                    guard current() else { return }
                    cursor = update.preview
                    // Keep displaying the last draft until a snapshot supplies
                    // the saved reply or a waiting, failed or cancelled state.
                    if let cursor { receive(.draft(cursor)) }
                } catch ServerError.response(404, _) {
                    return
                } catch {
                    guard current() else { return }
                    if (error as? ServerError)?.isUnauthorized == true {
                        receive(.revoked)
                        return
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }
}
