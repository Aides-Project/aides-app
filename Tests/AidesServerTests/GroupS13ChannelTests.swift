import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS13ChannelTests {
    typealias F = GroupS13ReadTests

    static func channel(_ call: @escaping HubSpotMCP.Call) async throws -> HubSpotMCP {
        try await HubSpotMCP.verified(subject: "11:20", selector: "11") { name, arguments in
            if name == "get_user_details" {
                return .object(["structuredContent": .object(["hubId": .int(11), "userId": .int(20)])])
            }
            return .object(["structuredContent": try await call(name, arguments)])
        }
    }

    @Test func customPipelineAndStagesUseOnlySchema() async throws {
        let crm = try await Self.channel { tool, args in
            #expect(tool == "discover_hubspot_schema" && args.isEmpty)
            return F.schema()
        }
        let operations: Set<String> = ["pipelines", "stages"]
        let pipelines = try await GroupS13.run(GroupS13Tests.scope("pipelines"), channel: crm, operations: operations)
        #expect(pipelines["items"]?.list.first?["title"] == .string("Enterprise"))
        let stages = try GroupS13Tests.scope("stages", ["pipeline": .string("custom")])
        let result = try await GroupS13.run(stages, channel: crm, operations: operations)
        #expect(result["items"]?.list.first?["id"] == .string("trial-X"))
        await #expect(throws: ComponentAdapterError.denied) {
            try await GroupS13.run(stages, channel: crm, operations: ["pipelines"])
        }
    }

    @Test func failureDoesNotBecomeAnEmptyResult() async throws {
        let scope = try GroupS13Tests.scope("contacts", F.linked)
        for mode in ["offline", "timeout", "revoked", "portal", "throttle", "empty"] {
            let crm = try await Self.channel { tool, args in
                switch tool {
                case "discover_hubspot_schema": return F.schema()
                case "get_crm_objects": return F.page([F.row(44, ["pipeline": .string("custom")])])
                case "search_crm_objects":
                    #expect(args["objectType"] == .string("contacts"))
                    switch mode {
                    case "timeout": throw ServiceTransportError.timeout
                    case "offline": throw ServiceTransportError.connection
                    case "revoked": throw ComponentAdapterError.denied
                    case "portal": return F.page([F.row(10, ["portalId": .int(22)])])
                    case "throttle": throw ComponentAdapterError.limit
                    default: return F.page([])
                    }
                default: throw ComponentAdapterError.invalid
                }
            }
            if mode == "empty" {
                let output = try await GroupS13.run(scope, channel: crm, operations: ["contacts"])
                #expect(output["status"] == .string("empty"))
            } else {
                await #expect(throws: (any Error).self) {
                    try await GroupS13.run(scope, channel: crm, operations: ["contacts"])
                }
            }
        }
    }

    @Test func followupRespectsDisabledOperations() async throws {
        let scope = try GroupS13Tests.scope("followup", ["pipeline": .string("custom")])
        let crm = try await Self.channel { tool, args in
            if tool == "discover_hubspot_schema" { return F.schema() }
            #expect(tool == "search_crm_objects" && args["objectType"] == .string("deals"))
            #expect(args["properties"]?.strings.contains("notes_next_activity_date") == false)
            return F.page([F.row(5, ["pipeline": .string("custom"), "dealstage": .string("trial-X"),
                "closedate": .string("2025-01-03T12:00:00Z"), "hs_is_closed": .string("false")])])
        }
        let output = try await GroupS13.run(scope, channel: crm, operations: ["followup", "tasks"])
        #expect(output["items"]?.list.first?["followup"] == .string("unknown"))
    }

    @Test func boundCountExpiresAndDoesNotCarryTaskDetails() async throws {
        let counters = HubSpotCounters()
        let now = Date.now
        let scope = try HubSpotScope(operation: "due", caller: "widget", subject: "11:20", selector: "11",
            input: .object(["resource": .string("11")]), now: now)
        let grant = DataPurposeGrant(source: "bound", expiresAt: now.addingTimeInterval(300), platform: [.display],
            user: [.display], resource: [.display], selection: [.display], sensitivity: [.display])
        let account = UUID(), device = UUID(), epoch = UUID(), generation = UUID(), binding = UUID()
        func key(_ id: UUID, _ gen: UUID) -> HubSpotCounters.Key {
            .init(device: id, account: account, generation: gen, binding: binding, areaEpoch: epoch,
                  portal: "11", sources: grant.sources)
        }
        let k = key(device, generation)
        let malformed = try scope.result([.object(["count": .int(1), "id": .string("11")])])
        let first = try #require(await counters.begin(k))
        await counters.save(malformed, key: k, grant: grant, asOf: now, lease: first)
        #expect(await counters.get(k, now: now) == nil)
        let receipt = try scope.result([.object(["count": .int(3)])])
        let older = try #require(await counters.begin(k))
        let latest = try #require(await counters.begin(k))
        await counters.save(receipt, key: k, grant: grant, asOf: now, lease: older)
        #expect(await counters.get(k, now: now) == nil)
        await counters.save(receipt, key: k, grant: grant, asOf: now, lease: latest)
        #expect(await counters.get(key(UUID(), generation), now: now) == nil)
        #expect(await counters.get(key(device, UUID()), now: now) == nil)
        #expect(await counters.get(k, now: now) == receipt)
        #expect(await counters.get(k, now: now.addingTimeInterval(60)) == nil)
        let revoked = try #require(await counters.begin(k))
        await counters.clear(account)
        await counters.save(receipt, key: k, grant: grant, asOf: now, lease: revoked)
        #expect(await counters.get(k, now: now) == nil)
    }
}
