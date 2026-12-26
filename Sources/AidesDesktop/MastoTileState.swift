import Foundation

/// Only local completion events, keyed by the current native View grant. Never
/// accept status bodies, item counts, instance names, account labels or drafts.
struct MastoTileState: Equatable {
    struct Grant: Hashable {
        let workspace, generation, view, connector, account: UUID
        let viewVersion, connectorVersion: Int
        let resourceDigest: Data
    }

    enum Refresh: Equatable {
        case updated, partial, offline, limited, stale, failed

        init(_ status: String) {
            switch status {
            case "ok", "empty": self = .updated
            case "partial": self = .partial
            case "offline": self = .offline
            case "rateLimited": self = .limited
            case "stale", "removed": self = .stale
            default: self = .failed
            }
        }
    }

    struct Event: Equatable {
        let refresh: Refresh
        let completed: Date

        init(_ status: String, at now: Date) {
            refresh = Refresh(status)
            completed = now
        }

        var expiry: Date { completed.addingTimeInterval(86_400) }
    }

    enum Bookmarks: Equatable {
        case notAllowed, notChecked, expired, checked(Event)
    }

    let bookmarks: Bookmarks
    let pending: Int?

    init(event: Event?, canRead: Bool, pending: Int?, now: Date) {
        if !canRead {
            bookmarks = .notAllowed
        } else if let event {
            bookmarks = event.completed <= now && now < event.expiry ? .checked(event) : .expired
        } else {
            bookmarks = .notChecked
        }
        // The native editor owns exactly one draft slot for this view.
        self.pending = pending.flatMap { (0...1).contains($0) ? $0 : nil }
    }
}
