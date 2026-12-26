import Foundation
import Testing
@testable import AidesServer

struct DataPurposeTests {
    private let all = Set(DataPurpose.allCases)
    private let deadline = Date(timeIntervalSince1970: 1_900_000_000)

    @Test func everyPurposeNeedsAllFiveAuthorities() {
        for target in all {
            for layer in 0...5 {
                let limited = all.subtracting([target])
                let grant = DataPurposeGrant(source: "sensor", expiresAt: deadline,
                    platform: layer == 0 ? limited : all, user: layer == 1 ? limited : all,
                    resource: layer == 2 ? limited : all, selection: layer == 3 ? limited : all,
                    sensitivity: layer == 4 ? limited : all)
                let now = deadline.addingTimeInterval(-1)
                #expect(grant.permits(target, current: ["sensor"], now: now) == (layer == 5))
                #expect(grant.allowed == (layer == 5 ? all : limited))
                #expect(!grant.permits(target, current: ["replacement"], now: now))
                #expect(!grant.permits(target, current: ["sensor"], now: deadline))
            }
        }
    }

    @Test func mergeDerivedRecordsWithoutRenewalOrPrivilegeGain() throws {
        let excerpt = DataPurposeGrant(source: "reading", expiresAt: deadline, platform: [.display, .localModel],
            user: all, resource: all, selection: all, sensitivity: all)
        let file = DataPurposeGrant(source: "drive", expiresAt: deadline.addingTimeInterval(-1),
            platform: [.display, .cloudModel], user: all, resource: all, selection: all, sensitivity: all)
        let mixed = DataPurposeGrant.combining([excerpt, file])
        let reload = try JSONDecoder().decode(DataPurposeGrant.self, from: JSONEncoder().encode(mixed))
        #expect(reload == mixed)
        #expect(reload.expiresAt == file.expiresAt)
        #expect(reload.allowed == [.display])
        #expect(reload.sources == ["reading", "drive"])
        #expect(!reload.permits(.display, current: ["reading"], now: deadline.addingTimeInterval(-5)))
        #expect(reload.permits(.display, current: ["drive", "reading"], now: deadline.addingTimeInterval(-5)))
        #expect(DataPurposeGrant.combining([]).allowed.isEmpty)
        #expect(DataPurposeGrant.combining([mixed, .combining([])]).allowed.isEmpty)
        #expect(excerpt.restricted(to: [.cloudModel]).allowed.isEmpty)
    }

    @Test func destinationComesFromActualCaller() {
        #expect(DataPurpose.destination(caller: "widget", local: nil) == .display)
        #expect(DataPurpose.destination(caller: "view", local: nil) == .display)
        #expect(DataPurpose.destination(caller: "automation", local: nil) == .automation)
        #expect(DataPurpose.destination(caller: "agent", local: true) == .localModel)
        #expect(DataPurpose.destination(caller: "agent", local: false) == .cloudModel)
        #expect(DataPurpose.destination(caller: "agent", local: nil) == nil)
        #expect(DataPurpose.destination(caller: "script", local: nil) == nil)
        #expect(DataPurpose.destination(caller: "widget", local: true) == nil)
    }
}
