import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct HealthTileSessionTests {
    private func reply(_ mean: Double = 25200, valid: Int = 5, unit: String = "seconds",
                       source: String = "Polar", expires: Date = .now.addingTimeInterval(120)) -> ComponentJSON {
        .object(["source":.string(source), "expires":.number(floor(expires.timeIntervalSince1970)),
                 "status":.string("ok"), "fetched":.number(123),
                 "current":.object(["mean":.number(mean),"unit":.string(unit),
                                     "valid":.number(Double(valid)), "missing":.number(Double(7 - valid))])])
    }

    @Test func hiddenUntilExplicitChoiceAndClearedOnExpiry() async {
        let session = HealthTileSession()
        let cutoff = Date.now.addingTimeInterval(60)
        var requests = 0
        #expect(session.metric == nil && session.result == nil)
        await session.show(.sleep, source:"Polar", until:cutoff, current:{ false }) {
            requests += 1
            return reply()
        }?.value
        #expect(requests == 0 && session.result == nil)
        await session.show(.sleep, source:"Polar", until:cutoff, current:{ true }) {
            requests += 1
            return reply()
        }?.value
        #expect(requests == 1 && session.metric == .sleep && session.deadline == cutoff)
        #expect(session.result == .average(25200,days:5,partial:false,fetched:Date(timeIntervalSince1970:123)))
        await session.show(.sleep, source:"Polar", until:cutoff, current:{ true }) {
            reply(expires:.distantPast)
        }?.value
        #expect(session.result == nil && session.deadline == nil && session.metric == nil)
    }

    @Test func neitherRevocationNorLateResponseCanResurrectAReading() async {
        let session = HealthTileSession()
        let until = Date.now.addingTimeInterval(60)
        var allowed = true
        await session.show(.sleep, source:"Polar", until:until, current:{ allowed }) {
            allowed = false
            return reply()
        }?.value
        #expect(session.result == nil)
        await session.show(.sleep, source:"Polar", until:until, current:{ true }) {
            session.clear()
            return reply()
        }?.value
        #expect(session.result == nil && session.metric == nil)
        var next: Task<Void, Never>?
        await session.show(.sleep, source:"Google Health", until:until, current:{ true }) {
            next = session.show(.weight, source:"Google Health", until:until, current:{ true }) {
                reply(65,valid:3,unit:"kg",source:"Google Health")
            }
            return reply(source:"Google Health")
        }?.value
        await next?.value
        #expect(session.metric == .weight)
        #expect(session.result == .average(65,days:3,partial:false,fetched:Date(timeIntervalSince1970:123)))
        session.clear()
        #expect(session.result == nil && session.deadline == nil && session.metric == nil)
    }

    @Test func unexpectedSourceOrUnitAndMissingDaysAreNotMeasurements() async {
        let session = HealthTileSession()
        let until = Date.now.addingTimeInterval(60)
        for value in [reply(source:"Google Health"),reply(unit:"kg"),reply(valid:8),reply(-1),reply(.nan),reply(.greatestFiniteMagnitude)] {
            await session.show(.sleep, source:"Polar", until:until, current:{ true }) { value }?.value
            #expect(session.result == .unavailable)
        }
        await session.show(.sleep, source:"Polar", until:until, current:{ true }) { reply(valid:0) }?.value
        #expect(session.result == .empty)
        await session.show(.activity, source:"Polar", until:until, current:{ true }) { reply(0) }?.value
        #expect(session.result == .average(0,days:5,partial:false,fetched:Date(timeIntervalSince1970:123)))
    }
}
