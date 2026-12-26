import AidesCore
import Foundation

extension ComponentClient {
    /// Called only by the native View after it has rechecked the response and
    /// its own lease. No network client, page results or draft fields on this path.
    func recordMastoBookmarks(view: ComponentJSON, status: String, now: Date = .now) {
        guard chatProject == nil, let access = MastoLocalAccess(self, view: view, now: now), access.canRead else { return }
        mastoBookmarks[access.grant] = .init(status, at: now)
    }

    /// An account can be paused even when the catalog revision is unchanged.
    func pruneMastoBookmarks(now: Date = .now) {
        guard !mastoBookmarks.isEmpty else { return }
        let available = Set(bindings.compactMap { view -> MastoTileState.Grant? in
            guard let access = MastoLocalAccess(self, view: view, now: now), access.canRead else { return nil }
            return access.grant
        })
        mastoBookmarks = mastoBookmarks.filter { available.contains($0.key) && $0.value.expiry > now }
    }

    func mastoTileState(_ widget: ComponentJSON, online: Bool, now: Date = .now,
                        pending: () -> Int?) -> MastoTileState? {
        guard online, let access = mastoTileAccess(widget, now: now) else { return nil }
        return MastoTileState(event: mastoBookmarks[access.grant], canRead: access.canRead,
                              pending: access.canDraft ? pending() : nil, now: now)
    }
}
