import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS10bPointTests {
    private let interval = CJ.object([
        "startTime":.string("2026-03-08T04:00:00Z"), "startUtcOffset":.string("-18000s"),
        "endTime":.string("2026-03-08T11:00:00Z"), "endUtcOffset":.string("-14400s")
    ])

    private func wearable(_ metric: HealthSelection.Metric = .sleep, source: CJ? = nil, account: String = "42",
                          fields: [String:CJ] = [:]) throws -> HealthPoint? {
        let kind = metric.dataType
        let item = CJ.object(["interval": interval].merging(fields) { _,new in new })
        var row = ["dataPointName":CJ.string("users/\(account)/dataTypes/\(kind)/dataPoints/abc-123"),kind:item]
        row["dataSource"] = source
        return try HealthPoint(.object(row), selection: GoogleHealthFixture.select(metric))
    }

    @Test func elapsedAndCivilDaysCrossMidnightAndDST() throws {
        let sleep = try #require(try wearable(fields: ["summary":.object(["minutesAsleep":.string("390")])]))
        #expect(sleep.item == .object([
            "id":.string("abc-123"), "device":.string("Google wearable"), "date":.string("2026-03-08"),
            "start":.string("2026-03-07T23:00:00-05:00"), "end":.string("2026-03-08T07:00:00-04:00"),
            "spanSeconds":.int(25_200), "asleepSeconds":.int(23_400)
        ]))
        #expect(try wearable()?.item["asleepSeconds"] == nil)
        let run = try #require(try wearable(.activity, fields: [
            "exerciseType":.string("RUNNING"),"displayName":.string("omitted"),"route":.string("omitted")]))
        #expect(run.item["date"] == .string("2026-03-07"))
        #expect(run.item["durationMillis"] == .int(25_200_000))
        #expect(run.item["sport"] == .string("RUNNING") && run.item.objectValue?.count == 7)
        #expect(throws: ComponentAdapterError.denied) { try wearable(account: "99") }
    }

    @Test func stageCoverageAndUnambiguousCorrections() throws {
        let stage = CJ.object(["startTime":interval["startTime"]!, "endTime":interval["endTime"]!, "type":.string("REM")])
        let older = try #require(try wearable(fields: ["stages":.array([stage]),
                                                     "updateTime":.string("2026-03-08T12:00:00.123Z")]))
        #expect(older.item["asleepSeconds"] == .int(25_200))
        #expect(try wearable(fields: ["stages":.array([stage,stage])])?.item["asleepSeconds"] == nil)
        let newer = try #require(try wearable(fields: ["summary":.object(["minutesAsleep":.string("0")]),
                                                     "updateTime":.string("2026-03-08T12:00:01.123456Z")]))
        var rows = [String:HealthPoint]()
        for point in [older,newer,older,newer] { try point.insert(into: &rows) }
        #expect(rows.count == 1 && rows["abc-123"]?.item["asleepSeconds"] == .int(0))
        #expect(throws: ComponentAdapterError.conflict) { try wearable()?.insert(into: &rows) }
    }

    @Test func noPhoneOrManualSessionsAndConservativeAttribution() throws {
        for kind in [HealthSelection.Metric.sleep,.activity] {
            #expect(try wearable(kind,source:.object(["recordingMethod":.string("MANUAL")])) == nil)
            #expect(try wearable(kind,source:.object(["device":.object(["formFactor":.string("PHONE")])])) == nil)
            #expect(try wearable(kind,source:.object(["platform":.string("FITBIT")]))?.item["device"] == .string("Google wearable"))
            let watch = CJ.object(["formFactor":.string("WATCH"),"manufacturer":.string("Google"),"displayName":.string("Pixel Watch 3")])
            let band = CJ.object(["formFactor":.string("FITNESS_BAND"),"manufacturer":.string("Fitbit")])
            #expect(try wearable(kind,source:.object(["device":watch]))?.item["device"] == .string("Pixel Watch"))
            #expect(try wearable(kind,source:.object(["device":band]))?.item["device"] == .string("Fitbit"))
        }
    }

    @Test func weightSamplesStaySeparateAndNeverBecomeWatchReadings() throws {
        func sample(_ id: String, _ method: String, _ form: String, unit: String = "kg", origin: String = "both") throws -> HealthPoint? {
            let time = CJ.object(["physicalTime":.string("2026-03-03T20:15:00.123Z"),"utcOffset":.string("19800s")])
            let source = CJ.object(["recordingMethod":.string(method),"device":.object(["formFactor":.string(form)])])
            let raw = CJ.object(["name":.string("users/me/dataTypes/weight/dataPoints/" + id),"dataSource":source,
                                  "weight":.object(["sampleTime":time,"weightGrams":.int(60_000),"notes":.string("omitted")])])
            return try HealthPoint(raw,selection: GoogleHealthFixture.select(.weight,fields:["unit":.string(unit),"origin":.string(origin)]))
        }
        var rows = [String:HealthPoint]()
        try sample("1","MANUAL","PHONE")?.insert(into:&rows)
        try sample("2","ACTIVELY_MEASURED","SCALE",unit:"lb")?.insert(into:&rows)
        #expect(rows.count == 2)
        #expect(rows["1"]?.item == .object(["id":.string("1"),"date":.string("2026-03-04"),"device":.string("manual"),
                                             "time":.string("2026-03-04T01:45:00.123+05:30"),"value":.int(60),"unit":.string("kg")]))
        #expect(rows["2"]?.item["device"] == .string("scale") && rows["2"]?.item["value"] == .number(60_000 / 453.59237))
        #expect(try sample("3","PASSIVELY_MEASURED","WATCH") == nil)
        #expect(try sample("4","MANUAL","PHONE",origin:"scale") == nil)
        #expect(try sample("5","ACTIVELY_MEASURED","SCALE",origin:"manual") == nil)
    }
}
