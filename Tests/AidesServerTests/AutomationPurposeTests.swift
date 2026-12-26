import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AutomationPurposeTests {
    static let all = Set(DataPurpose.allCases)

    static func grant(_ purposes: Set<DataPurpose> = all, source: String = "readwise",
                      until: Date = .now.addingTimeInterval(600)) -> DataPurposeGrant {
        DataPurposeGrant(source: source, expiresAt: until, platform: all, user: purposes,
                         resource: all, selection: all, sensitivity: all)
    }

    @Test(arguments: DataPurpose.allCases)
    func automaticCheckpointAndSummaryAreIndependent(_ denied: DataPurpose) throws {
        let live = Self.grant(Self.all.subtracting([denied]))
        let checkpoint = try? AutomationAuthority.pins(live, summarizing: false)
        let summary = try? AutomationAuthority.pins(live, summarizing: true)
        #expect((checkpoint == nil) == [.storage, .automation].contains(denied))
        #expect((summary == nil) == [.storage, .automation, .localModel].contains(denied))
    }

    @Test func oldResultsCannotRenewTheirRetentionOrChangeSources() throws {
        let expiry = Date.now.addingTimeInterval(180)
        let prior = Self.grant(until: expiry)
        let live = Self.grant()
        #expect(try AutomationAuthority.pins(live, summarizing: false) ==
                AutomationAuthority.pins(prior, summarizing: false))
        #expect(try AutomationAuthority.pins(nil, summarizing: false).isEmpty)
        let auth = AutomationAuthority(lock: "pinned", grant: live)
        try auth.check(prior, retained: true)
        try auth.check(nil, retained: false)
        #expect(throws: ComponentAdapterError.denied) { try auth.check(nil, retained: true) }
        #expect(throws: ComponentAdapterError.denied) { try auth.check(prior, retained: true, now: expiry) }
        #expect(throws: ComponentAdapterError.denied) { try auth.check(Self.grant(source: "dropbox"), retained: true) }
        let narrower = AutomationAuthority(lock: "pinned", grant: Self.grant([.storage, .automation]))
        #expect(throws: ComponentAdapterError.denied) { try narrower.check(prior, retained: true) }
        let legacy = AutomationAuthority(lock: "legacy", grant: nil)
        try legacy.check(nil, retained: true)
        #expect(throws: ComponentAdapterError.denied) { try legacy.check(prior, retained: true) }
    }
}
