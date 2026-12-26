import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct HubSpotTileReceiptTests {
    typealias J = ComponentJSON
    static let time = Date(timeIntervalSince1970: 1_800_000_000)

    static func payload(_ status: String, count: Int? = nil, stamp: Date = time) -> J {
        let header = J.object(["source":.string("HubSpot"),"resource":.string("123"),
            "page":.number(1),"asOf":.string(stamp.ISO8601Format()),"status":.string(status)])
        return header.updating("summary",.array([header])).updating("items",.array(
            count.map { [.object(["count": .number(Double($0))])] } ?? []))
    }

    private func project(_ data: J, age: Double = 0, expiry: Double = 300) -> HubSpotTileReceipt? {
        HubSpotTileReceipt(data,portal:"123",accessDeadline:Self.time.addingTimeInterval(expiry),
                           now:Self.time.addingTimeInterval(age))
    }

    @Test func neverExtendsForegroundDeadline() throws {
        let data = Self.payload("partial",count:100)
        let counter = try #require(project(data,age:59))
        #expect(counter.value == .count(100,partial:true))
        #expect(counter.current(at:Self.time.addingTimeInterval(59.9)))
        #expect(!counter.current(at:Self.time.addingTimeInterval(60)))
        #expect(project(data,age:60) == nil)
        #expect(project(data,age:-1) == nil)
        #expect(project(data,age:12,expiry:12) == nil)
        #expect(project(data,age:11,expiry:12)?.deadline == Self.time.addingTimeInterval(12))
    }

    @Test func zeroUnknownAndLoginNeverSubstituteForEachOther() {
        #expect(project(Self.payload("ok",count:0))?.value == .count(0,partial:false))
        #expect(project(Self.payload("partial",count:0))?.value == .count(0,partial:true))
        #expect(project(Self.payload("unknown"))?.value == .unknown)
        #expect(project(Self.payload("login"))?.value == .login)
        for value in [Self.payload("ok"),Self.payload("empty"),Self.payload("partial"),
                      Self.payload("ok",count:-1),Self.payload("ok",count:101),
                      Self.payload("unknown",count:0),Self.payload("login",count:0)] {
            #expect(project(value) == nil)
        }
    }

    @Test func rejectsDetailsAndMismatches() {
        let data = Self.payload("ok",count:1)
        let row = J.object(["count":.number(1)])
        let detail = row.updating("id",.string("99"))
        for invalid in [data.updating("resource",.string("456")), data.updating("source",.string("Other")),
                        data.updating("summary",.array([detail])), data.updating("page",.number(2)),
                        data.updating("items",.array([detail])), data.updating("items",.array([row,row])),
                        data.updating("items",.array([row.updating("count",.number(1.5))])),
                        data.updating("next",.number(2))] {
            #expect(project(invalid) == nil)
        }
    }
}
