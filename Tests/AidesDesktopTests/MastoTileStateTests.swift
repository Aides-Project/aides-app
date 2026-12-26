import Foundation
import Testing
@testable import AidesDesktop

struct MastoTileStateTests {
    @Test func bookmarkStatusIsLocalAndContainsNoRemoteText() {
        let now = Date(timeIntervalSince1970: 99_000)
        let cases: [(String, MastoTileState.Refresh)] = [
            ("ok", .updated), ("empty", .updated), ("partial", .partial),
            ("rateLimited", .limited), ("offline", .offline), ("stale", .stale),
            ("removed", .stale), ("failed", .failed), ("unexpected message", .failed)
        ]
        for (raw, expected) in cases {
            let event = MastoTileState.Event(raw, at: now)
            #expect(event.refresh == expected)
            #expect(!String(reflecting: event).contains("unexpected message"))
            let result = MastoTileState(event: event, canRead: true, pending: 0, now: now)
            #expect(result.bookmarks == .checked(event))
            #expect(result.pending == 0)
        }
    }

    @Test func expiryClockRollbackAndMissingCountsNeverClaimSuccessOrZero() {
        let now = Date(timeIntervalSince1970: 99_000)
        let event = MastoTileState.Event("ok", at: now)
        for time in [now.addingTimeInterval(-1), event.expiry, event.expiry.addingTimeInterval(1)] {
            let state = MastoTileState(event: event, canRead: true, pending: nil, now: time)
            #expect(state.bookmarks == .expired)
            #expect(state.pending == nil)
        }
        let noBookmarks = MastoTileState(event: event, canRead: false, pending: 1, now: now)
        #expect(noBookmarks.bookmarks == .notAllowed)
        #expect(noBookmarks.pending == 1)
        let firstUse = MastoTileState(event: nil, canRead: true, pending: -1, now: now)
        #expect(firstUse.bookmarks == .notChecked)
        #expect(firstUse.pending == nil)
        let impossible = MastoTileState(event: nil, canRead: true, pending: 2, now: now)
        #expect(impossible.pending == nil)
    }
}
