import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS10aProjectionTests {
    private let night = "2025-03-09"
    private func sleep(_ states: [(String,String)], battery: Bool = false) throws -> CJ {
        let changes = states.map { CJ.object(["newState": .string("SLEEP_STATE_" + $0.1),
                                              "offsetFromStart": .string($0.0)]) }
        let graph = CJ.object([
            "sleepStart":.string("2025-03-08T23:00:00.000-05:00"), "sleepEnd":.string("2025-03-09T08:00:00-04:00"),
            "sleepStartOffsetSeconds":.int(-300), "sleepEndOffsetSeconds":.int(120), "batteryRanOut":.bool(battery),
            "birthday":.string("excluded"), "deviceReference":.string("excluded"), "sleepStateChanges":.array(changes)
        ])
        let row = CJ.object(["sleepDate":.string(night),"sleepResult":.object(["hypnogram": graph])])
        return try #require(try PolarSleep.night(row, date: night))
    }

    @Test func springForwardAndInterruptions() throws {
        let value = try sleep([("0s","NON_REM1"),("3600.5s","WAKE"),("7200.5s","REM")])
        #expect(value["spanSeconds"] == .int(28_800) && value["asleepSeconds"] == .int(25_200))
        #expect(value["startOffsetSeconds"] == .int(-300) && value["endOffsetSeconds"] == .int(120))
        #expect(value["date"] == .string(night) && value["id"] == .string(night))
        #expect(value.objectValue?.count == 8)
        #expect(try sleep([("0s","WAKE")])["asleepSeconds"] == .int(0))
    }

    @Test func incompleteHypnogramsDoNotImplySleep() throws {
        for states in [[],[("30s","REM")],[("0s","UNKNOWN")],[("0s","REM"),("0s","WAKE")],
                       [("0s","REM"),("60000s","REM")],[("0s","REM"),("90s","NON_REM3"),("30s","WAKE")]] {
            let value = try sleep(states)
            #expect(value["asleepSeconds"] == nil && value["spanSeconds"] == .int(28_800))
        }
        #expect(try sleep([("0s","REM")],battery:true)["asleepSeconds"] == nil)
        #expect(throws: ComponentAdapterError.invalid) {
            try PolarTime.timestamp("2025-02-30T12:00:00Z", offsetRequired: true)
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try PolarTime.timestamp("2025-03-02T12:00:00", offsetRequired: true)
        }
    }

    private func workout(_ revision: String, duration: Int) -> CJ {
        .object(["identifier":.object(["id":.string("fixture-sport")]),"modified":.string(revision),
                 "startTime":.string("2025-03-09T12:00:00.000"),"stopTime":.string("2025-03-09T13:00:00.000"),
                 "timezoneOffsetMinutes":.int(-240),"durationMillis":.int(duration),"distanceMeters":.number(2500.5),
                 "sport":.object(["id":.string("42")]),"hrAvg":.int(125),"note":.string("excluded"),
                 "deviceId":.string("excluded"),"latitude":.number(32.5),"physicalInformation":.object(["weightKg":.int(60)]),
                 "exercises":.array([.object(["durationMillis":.int(duration),"hrAvg":.int(165)])])])
    }

    @Test func latestRevisionOnlyWithoutSegmentsOrBodyData() throws {
        let old = workout("2025-03-09T17:00:00.004",duration:1_800_000)
        let new = workout("2025-03-10T07:00:00.004",duration:3_600_000)
        let basic = try PolarSample.request("training")
        let rows = try PolarTraining.sessions([new,old,new], selection:basic)
        #expect(rows.count == 1)
        #expect(rows.first?["durationMillis"] == .int(3_600_000))
        #expect(rows.first?["distanceMeters"] == .number(2500.5))
        #expect(rows.first?["offsetMinutes"] == .int(-240))
        #expect(rows.first?["averageBpm"] == nil && rows.first?.objectValue?.count == 9)
        let enabled = try PolarSample.request("training", fields:["heartRate":.string("yes")])
        let optIn = try PolarTraining.sessions([old,new], selection:enabled)
        #expect(optIn.first?["averageBpm"] == .int(125))
        let ambiguous = workout("2025-03-10T07:00:00.004",duration:0)
        #expect(throws: ComponentAdapterError.conflict) { try PolarTraining.sessions([new,ambiguous], selection:basic) }
        let earlier = try PolarSample.request("training", to:"2025-03-09")
        #expect(throws: ComponentAdapterError.invalid) { try PolarTraining.sessions([old], selection:earlier) }
    }
}
