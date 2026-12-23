import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MailStatisticsTests {
    @Test func scopesAndRoutes() throws {
        let routes = MailStatisticsService.routes
        #expect(routes.count == 12)
        #expect(Set(routes.map(\.profile)) == ["fastmail","outlook","imap","icloud"])
        for route in routes {
            let metric = try #require(MailStatistics.Metric(rawValue:route.operation))
            #expect(route.action == "read" && route.callers == ["widget"] && route.inputs.isEmpty)
            #expect(route.scopes == ["mail.list","mail.sync",metric.scope])
            let operations: Set<String> = ["refresh",route.operation]
            #expect(MailStatistics.selected(scopes:route.scopes,operations:operations) == [metric])
            for missing in route.scopes {
                #expect(MailStatistics.selected(scopes:route.scopes.subtracting([missing]),operations:operations).isEmpty)
            }
            for missing in operations {
                #expect(MailStatistics.selected(scopes:route.scopes,operations:operations.subtracting([missing])).isEmpty)
            }
        }
    }

    @Test func calendarAndProjection() throws {
        let zone = try #require(TimeZone(identifier:"America/New_York"))
        let plan = MailStatistics(metrics:Set(MailStatistics.Metric.allCases),zone:zone)
        // 23-hour day. The right endpoint belongs to the following date.
        let start = try MailStatistics.Item.timestamp("2026-03-08T05:00:00Z")
        let end = try MailStatistics.Item.timestamp("2026-03-09T04:00:00.000Z")
        let items: [MailStatistics.Item] = [
            .init(starred:true,unread:true,received:start),
            .init(starred:true,unread:false,received:end),
            .init(starred:false,unread:true,received:start.addingTimeInterval(-1))
        ]
        let changes = try plan.changes(items,partial:true,at:start)
        #expect(changes.count == 3)
        for change in changes {
            guard case .upsert(let key,let value) = change else { Issue.record("Unexpected deletion"); continue }
            let metric = try #require(MailStatistics.Metric(rawValue:String(key.dropFirst(5))))
            let cache = SyncSnapshot(result:.object(["value":value,"updated":.string("time")]),lastRefresh:0,stale:false)
            let result = MailStatisticsService.projection(cache,metric:metric,now:start)
            #expect(result == .object(["status":.string("partial"),"count":.int(metric == .important ? 2:1),
                                       "updated":.string("time"),"stale":.bool(false)]))
            #expect(MailStatisticsService.projection(cache,metric:metric,now:end)["stale"] == .bool(metric == .today))
        }
        #expect(MailStatisticsService.projection(nil,metric:.pending) == .object(["status":.string("empty")]))
        #expect(throws:ComponentAdapterError.invalid) {
            try plan.changes(Array(repeating:items[0],count:51),partial:false)
        }
    }
}

#if DEBUG
extension MailStatisticsTests {
    static let path = ProcessInfo.processInfo.environment["AIDES_TEST_MAIL_STATISTICS_ARCHIVE"]

    static func checkWidgets(_ service: AidesService, registry: ComponentRegistry, source: ComponentBinding,
                             device: UUID, otherDevice: UUID, delivery: ComponentDelivery,
                             rule: UUID, stale: Bool, partial: Bool) async throws {
        let state = await service.store.snapshot()
        let result = try state.automation(#require(state.components.rules[rule]))
        let updated = try #require(result.result?["updated"])
        #expect(result.result?.objectValue?.count == 3)
        let checkpoint = try state.components.checkpoint(rule)
        #expect(checkpoint?.draft == nil)
        let rows = try #require(checkpoint?.committed?.rows)
        #expect(rows.keys.filter { $0.hasPrefix("mail.") }.count == 3)
        let installation = try #require(UUID(uuidString:source.component))
        for (name,count) in [("important",2),("pending",1),("today",0)] {
            let widget = try await service.store.update { state in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(source.area),
                    "kind":.string("widget"),"entry":.string(source.entry + "-" + name),
                    "connector":.id(source.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            func read(_ client: UUID, operation: String) async throws -> CJ {
                let response = try await service.invokePage(.object(["action":.string("invoke"),"area":.id(source.area),
                    "binding":.id(widget.id),"version":.int(widget.version),"operation":.string(operation),
                    "requestID":.id(UUID()),"hostCapabilities":HostCapability.advertisement,
                    "presentationVersion":.int(4),"readOnly":.bool(true),"input":.object([:])]),
                    device:client,delivery:delivery)
                return try #require(response["data"])
            }
            let value = try await read(device,operation:name)
            #expect(value == .object(["status":.string(partial ? "partial":"ok"),"count":.int(count),
                                      "updated":updated,"stale":.bool(stale)]))
            #expect(try await read(otherDevice,operation:name) == .object(["status":.string("empty")]))
            await #expect(throws:(any Error).self) { try await read(device,operation:"snapshot") }
        }
    }
}
#endif
