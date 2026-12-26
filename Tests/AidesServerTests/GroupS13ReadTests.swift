import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS13ReadTests {
    static let linked: [String: CJ] = ["pipeline": .string("custom"), "deal": .string("44")]

    static func schema(omit: Set<String> = [], sensitive: Bool = false, team: String = "") -> CJ {
        let stage = CJ.object(["id": .string("trial-X"), "label": .string("Demo")])
        let pipeline = CJ.object(["id": .string("custom"), "label": .string("Enterprise"), "stages": .array([stage])])
        let types = (["deals", "contacts", "tasks"] + HubSpotCRM.activities).map { name -> CJ in
            .object(["name": .string(name), "canRead": .bool(!omit.contains(name)),
                     "readAccess": .string(team == name ? "TEAM" : "ALL"),
                     "pipelines": .array(name == "deals" ? [pipeline] : [])])
        }
        return .object(["objectTypes": .array(types), "sensitiveDataEnabled": .bool(sensitive)])
    }

    static func row(_ id: Int, _ properties: [String: CJ]) -> CJ {
        .object(["id": .string(String(id)), "properties": .object(properties)])
    }

    static func page(_ rows: [CJ], total: Int? = nil) -> CJ {
        .object(["results": .array(rows), "total": .int(total ?? rows.count)])
    }

    static func fixture(_ name: String, input: [String: CJ] = linked, schema: CJ = schema(),
                        pipeline: String = "custom",
                        search: @escaping @Sendable ([String: CJ]) throws -> CJ) throws -> HubSpotCRM {
        let scope = try GroupS13Tests.scope(name, input)
        return HubSpotCRM(scope: scope, read: { tool, args in
            switch tool {
            case .schema:
                #expect(args.isEmpty)
                return schema
            case .objects:
                #expect(args["objectIds"] == .array([.string("44")]))
                #expect(args["properties"] == .array([.string("pipeline")]))
                return page([row(44, ["pipeline": .string(pipeline)])])
            case .search:
                if input["deal"] != nil {
                    #expect(args["filterGroups"]?.list.first?["filters"]?.list.contains(
                        HubSpotCRM.filter("associations.deal", "EQ", "44")) == true)
                }
                return try search(args)
            }
        }, activityChecks: true)
    }

    @Test func namedStagesAndPreciseDealFilters() async throws {
        let args: [String: CJ] = ["pipeline": .string("custom"), "stage": .string("trial-X"),
            "owner": .string("9"), "start": .string("2024-12-31"), "end": .string("2024-12-31")]
        let crm = try Self.fixture("deals", input: args) { request in
            #expect(request["filterGroups"]?.list.first?["filters"]?.list.count == 5)
            #expect(request["objectType"] == .string("deals"))
            return Self.page([Self.row(44, ["pipeline": .string("custom"), "dealstage": .string("trial-X"),
                "dealname": .string("Demo"), "hubspot_owner_id": .string("9"),
                "closedate": .string("2024-12-31T23:59:59.100Z")])])
        }
        let deal = try await crm.run()["items"]?.list.first
        #expect(deal?["stageTitle"] == .string("Demo"))
        #expect(deal?["url"] == .string("https://app.hubspot.com/contacts/11/record/0-3/44"))
        for (key, bad) in [("hubspot_owner_id", "99"), ("closedate", "2025-01-01T00:00:00Z"),
                           ("pipeline", "other"), ("dealstage", "trial-Y")] {
            let other = try Self.fixture("deals", input: args) { _ in
                var fields: [String: CJ] = ["pipeline": .string("custom"), "dealstage": .string("trial-X"),
                    "hubspot_owner_id": .string("9"), "closedate": .string("2024-12-31T12:00:00Z")]
                fields[key] = .string(bad)
                return Self.page([Self.row(44, fields)])
            }
            await #expect(throws: ComponentAdapterError.denied) { try await other.run() }
        }
    }

    @Test func independentPermissionsAndDuplicateNames() async throws {
        let crm = try Self.fixture("contacts", schema: Self.schema(omit: ["tasks"])) { args in
            #expect(args["properties"] == .array([.string("firstname"), .string("lastname")]))
            return Self.page([2, 3].map { Self.row($0, ["firstname": .string("Alex"), "email": .string("hide@invalid")]) })
        }
        let items = try #require(try await crm.run()["items"]?.arrayValue)
        #expect(items.count == 2 && items[0]["title"] == items[1]["title"])
        #expect(items[0]["url"] != items[1]["url"] && items[0]["email"] == nil)
        let denied = try Self.fixture("contacts", schema: Self.schema(omit: ["contacts"])) { _ in
            throw ComponentAdapterError.denied
        }
        #expect(try await denied.run()["status"] == .string("unknown"))
        let changed = try Self.fixture("contacts", pipeline: "other") { _ in throw ComponentAdapterError.failed }
        await #expect(throws: ComponentAdapterError.denied) { try await changed.run() }
    }

    @Test func partialActivityHasNoBodies() async throws {
        let crm = try Self.fixture("activities", schema: Self.schema(omit: ["emails", "notes", "meetings"])) { args in
            #expect(args["objectType"] == .string("calls"))
            #expect(args["properties"] == .array([.string("hs_timestamp")]))
            return Self.page([Self.row(1, ["hs_timestamp": .string("2024-12-20T13:10:00Z"), "body": .string("private")])])
        }
        let result = try await crm.run()
        #expect(result["status"] == .string("partial"))
        #expect(result["items"]?.list.first?["body"] == nil)
        let sensitive = try Self.fixture("activities", schema: Self.schema(sensitive: true)) { _ in throw ComponentAdapterError.denied }
        #expect(try await sensitive.run()["status"] == .string("unknown"))
    }

    @Test func noFollowupNeedsPositiveEvidence() async throws {
        for mode in ["missing", "partial", "omitted", "scheduled", "pending", "open"] {
            let schema = Self.schema(omit: mode == "missing" ? ["calls"] : [], team: mode == "partial" ? "tasks" : "")
            let crm = try Self.fixture("followup", input: ["pipeline": .string("custom")], schema: schema) { args in
                if args["objectType"] == .string("tasks") {
                    #expect(mode == "pending" || mode == "open")
                    return Self.page(mode == "pending" ? [Self.row(2, ["hs_task_status": .string("NOT_STARTED")])] : [])
                }
                var properties: [String: CJ] = ["pipeline": .string("custom"), "dealstage": .string("trial-X"),
                    "closedate": .string("2025-01-05T18:00:00Z"), "hs_is_closed": .string("false")]
                if mode != "omitted" {
                    properties["notes_next_activity_date"] = mode == "scheduled" ? .string("2025-01-03T12:00:00Z") : .null
                }
                return Self.page([Self.row(44, properties)])
            }
            let output = try await crm.run()
            if mode == "pending" || mode == "scheduled" {
                #expect(output["status"] == .string("empty"))
            } else {
                #expect(output["items"]?.list.first?["followup"] == .string(mode == "open" ? "review" : "unknown"))
            }
        }
    }

    @Test func dueTasksProjectCountOnly() async throws {
        let crm = try Self.fixture("due", input: [:], schema: Self.schema(omit: ["deals"], team: "tasks")) { args in
            #expect(args["properties"] == .array([.string("hs_task_status"), .string("hs_timestamp")]))
            return Self.page([Self.row(12, ["hs_task_status": .string("NOT_STARTED"), "hs_timestamp": .string("1735689600000")])])
        }
        let due = try await crm.run()
        #expect(due["items"] == .array([.object(["count": .int(1)])]))
        #expect(due["status"] == .string("partial"))
        let invalid = try Self.fixture("due", input: [:]) { _ in
            Self.page([Self.row(12, ["hs_task_status": .string("NOT_STARTED"), "hs_timestamp": .string("1735689600001")])])
        }
        await #expect(throws: ComponentAdapterError.denied) { try await invalid.run() }
    }

    @Test func taskPagesBoundOffsetAndAvoidRepetition() async throws {
        let input = Self.linked.merging(["page": .int(2)]) { _, value in value }
        for repeatID in [true, false] {
            let crm = try Self.fixture("tasks", input: input) { args in
                let first = args["offset"] == .int(0)
                let ids = first ? Array(1...20) : [repeatID ? 1 : 21]
                return Self.page(ids.map { Self.row($0, ["hs_task_status": .string("IN_PROGRESS")]) }, total: 21)
            }
            if repeatID {
                await #expect(throws: ComponentAdapterError.conflict) { try await crm.run() }
            } else {
                #expect(try await crm.run()["items"]?.list.first?["id"] == .string("21"))
            }
        }
    }
}
