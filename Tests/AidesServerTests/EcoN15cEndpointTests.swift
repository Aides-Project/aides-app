import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN15cEndpointTests {
    @Test func fixedTransitFeedsOnly() throws {
        let target = try ServiceEndpoint(official: "https://cdn.mbta.com/realtime")
        let read = try ServiceCommand.get.prepare(on: target, path: [], action: "read", headers: [:])
        for path in ["TripUpdates.json", "Alerts.json"] {
            let url = try target.url(segments: [path])
            try PublicServiceAPI.check(read, endpoint: target, url: url, limit: 4 << 20)
            #expect(throws: ComponentAdapterError.limit) {
                try PublicServiceAPI.check(read, endpoint: target, url: url, limit: (4 << 20) + 1)
            }
            let query = try target.url(segments: [path], query: [.init(name: "stop", value: "123")])
            #expect(throws: ComponentAdapterError.denied) {
                try PublicServiceAPI.check(read, endpoint: target, url: query, limit: 256)
            }
            let extra = ServicePlan(method: "GET", headers: ["user-agent":"123"], body: nil, mutating: false)
            #expect(throws: ComponentAdapterError.denied) {
                try PublicServiceAPI.check(extra, endpoint: target, url: url, limit: 256)
            }
        }
        for path in ["TripUpdates.pb", "VehiclePositions.json", "Alerts_enhanced.json"] {
            let url = try target.url(segments: [path])
            #expect(throws: ComponentAdapterError.denied) {
                try PublicServiceAPI.check(read, endpoint: target, url: url, limit: 256)
            }
        }
    }
}
