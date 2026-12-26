import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH03CardTests {
    @Test func nativeResultsCannotBeReplayedAsChatOrOfferedToEitherModel() {
        for id in ["asana", "miro", "telegram", "discord", "googlehealth", "polar", "shopify", "anilist"] {
            for profile in [id, id + "agent", "oauth.v2." + id] {
                let execution = CJ.object(["adapter": .string("host"), "capability": .string("service"),
                                           "action": .string("read"), "profile": .object(["id": .string(profile)])])
                #expect(DataPurposePolicy.managed(execution))
                #expect(ContentUse.privateTurn(execution))
                for layout in ["chart", "list", "table", "text"] {
                    #expect(!ChatCardRecord.Authority.allowsGenericCard(execution: execution, layout: layout))
                }
                let all = Set(DataPurpose.allCases)
                let grant = DataPurposeGrant(source: profile, expiresAt: .distantFuture, platform: all, user: all,
                    resource: all, selection: all, sensitivity: DataPurposePolicy.sensitivity(for: profile))
                for local in [true, false] {
                    #expect(throws: (any Error).self) {
                        try CloudBoundary.validateModelUse(grant, current: grant, local: local)
                    }
                }
            }
        }
    }
}
