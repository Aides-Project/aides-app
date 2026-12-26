import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS13VisibilityTests {
    private typealias F = GroupS13ReadTests
    private static let filter: [String: CJ] = ["pipeline": .string("custom")]
    private static let deal: CJ = F.row(44, ["pipeline": .string("custom"), "dealstage": .string("trial-X"),
        "closedate": .string("2025-01-05T18:00:00Z"), "hs_is_closed": .string("false"),
        "notes_next_activity_date": .null])

    private static func adding(_ field: String, _ value: CJ, to row: CJ) -> CJ {
        var copy = row.objectValue ?? [:]
        copy[field] = value
        return .object(copy)
    }

    @Test func ambiguousSchemaCannotStartAQuery() async throws {
        for field in ["partial", "redacted", "incomplete", "truncated", "sensitive", "isError"] {
            for value: CJ in [.bool(true), .string("false"), .int(0), .null] {
                let schema = Self.adding(field, value, to: F.schema())
                let crm = try F.fixture("followup", input: Self.filter, schema: schema) { _ in
                    Issue.record("Schema with an ambiguous visibility flag must block CRM reads")
                    throw ComponentAdapterError.denied
                }
                await #expect(throws: ComponentAdapterError.denied) { try await crm.run() }
            }
        }
    }

    @Test func explicitFalseIsDifferentFromAmbiguousPermission() throws {
        let schema = Self.adding("redacted", .bool(false), to: F.schema())
        #expect(try HubSpotCRM.Access(schema).full("notes"))
        for value: CJ in [.int(0), .string("false"), .null] {
            let invalid = Self.adding("sensitiveDataEnabled", value, to: schema)
            #expect(throws: ComponentAdapterError.denied) { try HubSpotCRM.Access(invalid) }
        }
    }

    @Test func uncertainDealCannotStartTaskProbe() async throws {
        let fields = try #require(Self.deal["properties"])
        let blank = Self.adding("notes_next_activity_date", .string(""), to: fields)
        for restricted in [true, false] {
            let schema = F.schema(team: restricted ? "deals" : "")
            let crm = try F.fixture("followup", input: Self.filter, schema: schema) { args in
                #expect(args["objectType"] == .string("deals"))
                return F.page([restricted ? Self.deal : Self.adding("properties", blank, to: Self.deal)])
            }
            let result = try await crm.run()
            #expect(result["items"]?.list.first?["followup"] == .string("unknown"))
        }
    }

    @Test func incompleteObjectMustNotStartAssociationSearch() async throws {
        let scope = try GroupS13Tests.scope("contacts", F.linked)
        let attributes = try #require(Self.deal["properties"])
        for flag in ["partial", "redacted", "sensitive", "archived"] {
            for value: CJ in [.bool(true), .string("false"), .null] {
                let object = Self.adding("properties", Self.adding(flag, value, to: attributes), to: Self.deal)
                for body in [Self.adding(flag, value, to: F.page([Self.deal])),
                             F.page([Self.adding(flag, value, to: Self.deal)]), F.page([object])] {
                    let crm = HubSpotCRM(scope: scope) { tool, _ in
                        switch tool {
                        case .schema: return F.schema()
                        case .objects: return body
                        case .search:
                            Issue.record("No association lookup without the complete visible parent")
                            throw ComponentAdapterError.denied
                        }
                    }
                    await #expect(throws: ComponentAdapterError.denied) { try await crm.run() }
                }
            }
        }
    }

    @Test func ambiguousPermissionsCannotJustifyTaskProbe() async throws {
        let types = try #require(F.schema()["objectTypes"]?.arrayValue)
        for field in ["redacted", "sensitive", "partial"] {
            for value: CJ in [.bool(true), .string("false"), .null] {
                let changed = types.map { item in
                    item["name"] == .string("notes") ? Self.adding(field, value, to: item) : item
                }
                let schema = Self.adding("objectTypes", .array(changed), to: F.schema())
                let crm = try F.fixture("followup", input: Self.filter, schema: schema) { args in
                    #expect(args["objectType"] == .string("deals"))
                    #expect(args["properties"]?.strings.contains("notes_next_activity_date") == false)
                    return F.page([Self.deal])
                }
                let result = try await crm.run()
                #expect(result["items"]?.list.first?["followup"] == .string("unknown"))
            }
        }
    }

    @Test func incompleteSearchCanNeverEstablishNoFollowup() async throws {
        for field in ["redacted", "partial", "incomplete", "truncated"] {
            for value: CJ in [.bool(true), .string("false"), .null] {
                for affected in ["deals", "tasks"] {
                    let crm = try F.fixture("followup", input: Self.filter) { args in
                        let deals = args["objectType"] == .string("deals")
                        #expect(deals || affected == "tasks")
                        let page = F.page(deals ? [Self.deal] : [])
                        return args["objectType"] == .string(affected) ? Self.adding(field, value, to: page) : page
                    }
                    let result = try await crm.run()
                    #expect(result["items"]?.list.first?["followup"] == .string("unknown"))
                }
            }
        }
    }

    @Test func sensitiveOrAmbiguousSearchRowsAreNotProjected() async throws {
        for value: CJ in [.bool(true), .string("false"), .int(0), .null] {
            for body in [Self.adding("sensitive", value, to: F.page([Self.deal])),
                         F.page([Self.adding("sensitive", value, to: Self.deal)]),
                         F.page([Self.adding("redacted", value, to: Self.deal)])] {
                let crm = try F.fixture("followup", input: Self.filter) { args in
                    #expect(args["objectType"] == .string("deals"))
                    return body
                }
                await #expect(throws: ComponentAdapterError.denied) { try await crm.run() }
            }
        }
    }
}
