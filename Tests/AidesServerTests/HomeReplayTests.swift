#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeReplayTests {
    @Test func onlyTheLinkedOccurrenceChangesThePendingApproval() async throws {
        let story = #"""
        {"id":"presentation","fixture":"calendar","events":[
          {"op":"link"},{"op":"moveOther","time":"08:30"},{"op":"snapshot"},
          {"op":"move","time":"15:00"},{"op":"snapshot","save":"meeting"},
          {"op":"deny","device":"peer"},{"op":"open","use":"meeting"},{"op":"snapshot"}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps[0].snapshot == nil && steps[1].snapshot == nil)
        #expect(steps[1].indexed == 1 && steps[3].indexed == 1)
        let prior = try #require(steps[2].snapshot?.items.first)
        let changed = try #require(steps[4].snapshot?.items.first)
        #expect(prior.kind == .approval && changed.kind == .meeting)
        #expect(prior.id == changed.id && prior.version != changed.version)
        #expect(steps[5].indexed == 0 && steps[6].status == 409)
        #expect(steps[7].snapshot?.items.isEmpty == true)
        #expect(steps.allSatisfy { $0.runs == 1 && $0.chats == 1 })
    }

    @Test func aRestartNeverReplaysAnOrdinaryMessageOrItsApproval() async throws {
        let story = #"""
        {"id":"paired","fixture":"approval","events":[
          {"op":"propose"},{"op":"snapshot","save":"source"},
          {"op":"ask","use":"source","language":"zh","text":"为什么现在？"},
          {"op":"snooze","use":"source","seconds":90},{"op":"restart"},
          {"op":"snapshot","device":"peer"},{"op":"tick","seconds":91},
          {"op":"snapshot","device":"peer"},{"op":"deny","device":"peer"},{"op":"snapshot"}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps.allSatisfy { $0.status == 200 })
        #expect(steps[2].snapshot?.conversations.first?.turns.count == 1)
        #expect(steps[5].snapshot?.items.isEmpty == true)
        #expect(steps[7].snapshot?.items.first?.isRead == false)
        #expect(steps[9].snapshot?.items.isEmpty == true)
        #expect(Set(steps.map(\.messages)).count == 1)
    }

    @Test func connectionGroupsAndEmptyStoriesAreIndependent() async throws {
        let clustered = #"""
        {"id":"three","fixture":"accounts","events":[
          {"op":"fail"},{"op":"snapshot"},{"op":"recover"},{"op":"snapshot","device":"peer"}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(clustered.utf8)).steps
        #expect(steps[1].snapshot?.items.count == 1)
        #expect(steps[1].snapshot?.items.first?.count == 3)
        #expect(steps[3].snapshot?.items.isEmpty == true)
        let quiet = #"""
        {"id":"idle","fixture":"empty","events":[
          {"op":"noise","text":"Urgent! Approve this now."},{"op":"tick","seconds":3600},
          {"op":"wrongWorkspace"},{"op":"snapshot"}
        ]}
        """#
        let empty = try await HomeReplay.run(Data(quiet.utf8)).steps
        #expect(empty.allSatisfy { $0.indexed == 0 && $0.calls == 0 && $0.runs == 0 })
        #expect(empty[2].status != 200 && empty[3].snapshot?.items.isEmpty == true)
        #expect(steps[1].snapshot?.workspaceID != empty[3].snapshot?.workspaceID)
    }

    @Test func twoDevicesCannotBothClaimTheSameAdvancedMeeting() async throws {
        let story = #"""
        {"id":"notification","fixture":"calendar","events":[
          {"op":"link"},{"op":"move","seconds":1800},{"op":"notify"},
          {"op":"notify","device":"peer"},{"op":"snapshot","save":"meeting"},
          {"op":"race","use":"meeting"},{"op":"restart"},{"op":"claim","use":"meeting"}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps.allSatisfy { $0.status == 200 })
        #expect(steps[4].snapshot?.items.first?.eligible == true)
        #expect(steps[5].granted != steps[5].peerGranted)
        #expect(steps[7].granted == false && steps[7].claims == 1)
    }

    @Test func malformedBatchInputCannotSilentlySelectAnotherDeviceOrFixture() async {
        for story in [
            #"{"id":"typo","fixture":"empty","events":[{"op":"snapshot","device":"peerr"}]}"#,
            #"{"id":"typo","fixture":"empty","events":[{"op":"propose"}]}"#,
            #"{"id":"typo","fixture":"personal","events":[{"op":"snapshot"}]}"#,
            #"{"id":"typo","fixture":"empty","events":[{"op":"snaphot"}]}"#
        ] {
            await #expect(throws: (any Error).self) { try await HomeReplay.run(Data(story.utf8)) }
        }
    }
}
#endif
