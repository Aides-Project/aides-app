import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS02CollectionTests {
    private func request(_ operation: String = "object", _ id: String = "334627") throws -> MetRequest {
        try MetRequest(operation: operation, input: .object(["objectID": .string(id)]),
                       authority: ["fixture"], expires: .distantFuture)
    }

    private var fixture: [String: CJ] {
        ["objectID":.number(334627), "title":.string("Example print"), "artistDisplayName":.string("Example artist"),
         "objectDate":.string("ca. 1634"), "dimensions":.string("Sheet: 10 cm\r\nPlate: 9 cm"),
         "accessionNumber":.string("1994.110.1"), "department":.string("Drawings and Prints"),
         "medium":.string("Etching"), "creditLine":.string("Example gift, 1994"),
         "isPublicDomain":.bool(true), "rightsAndReproduction":.string(""),
         "primaryImageSmall":.string("https://images.metmuseum.org/CRDImages/dp/web-large/DP814405.jpg"),
         "metadataDate":.string("2025-03-06T04:54:30.007Z"),
         "objectURL":.string("https://www.metmuseum.org/art/collection/search/334627"),
         "tags":.string("Unapproved external field")]
    }

    private func response(_ value: CJ) throws -> ServiceResponse {
        ServiceResponse(status:200, headers:[:], body:try JSONEncoder().encode(value))
    }

    @Test func departmentAndSearchUseFixedPaths() async throws {
        let browse = try MetRequest(operation:"departments", input:.object([:]), authority:["view"], expires:.distantFuture)
        let row = CJ.object(["departmentId":.number(9), "displayName":.string("Drawings and Prints")])
        let content = try response(.object(["departments":.array([row])]))
        let departments = try await browse.run { path, query, _ in
            #expect(path == ["v1","departments"] && query.isEmpty)
            return content
        }
        #expect(departments["items"]?.list.first?["departmentId"] == .string("9"))
        let duplicates = try response(.object(["departments":.array([row,row])]))
        await #expect(throws: ComponentAdapterError.invalid) { try await browse.run { _,_,_ in duplicates } }
        let page = try MetRequest(operation:"search", input:.object(["query":.string("etching")]),
                                  authority:["view"], expires:.distantFuture)
        let found = try await page.run { path, _, _ in
            #expect(path == ["v1.1","search"])
            return ServiceResponse(status:200, headers:[:], body:Data(#"{"total":1,"objectIDs":[334627]}"#.utf8))
        }
        #expect(found["items"]?.list == [.object(["objectID":.string("334627")])])
        #expect(found["summary"]?.list.first?["total"] == .number(1))
        for body in [#"{"total":1,"objectIDs":[1.000000000000000001]}"#, #"{"total":0,"total":1,"objectIDs":[1]}"#] {
            await #expect(throws:(any Error).self) {
                try await page.run { _,_,_ in ServiceResponse(status:200, headers:[:], body:Data(body.utf8)) }
            }
        }
    }

    @Test func bookmarkAndModelProjectionsStaySeparate() async throws {
        let content = try response(.object(fixture))
        let view = try await request().run { path, query, _ in
            #expect(path == ["v1","objects","334627"] && query.isEmpty)
            return content
        }
        let row = try #require(view["items"]?.list.first)
        #expect(view["source"] == .string("met") && view["language"] == .string("en"))
        #expect(view["favoriteTitle"] == row["title"] && view["favoriteRevision"] == fixture["metadataDate"])
        #expect(view["favoriteID"] == .string("334627") && view["favoriteURL"] == fixture["objectURL"])
        #expect(view["favoriteCitation"]?.stringValue?.contains("Example gift, 1994") == true)
        #expect(row["openImage"] == .bool(true) && row["citation"]?.stringValue?.contains("CC0") == true)
        #expect(row["objectDate"] == .string("ca. 1634") && row["dimensions"] == .string("Sheet: 10 cm Plate: 9 cm"))
        let model = try await request("objectagent").run { _,_,_ in content }
        let fields = try #require(model["items"]?.list.first)
        #expect(model["summary"] == nil && model["favoriteTitle"] == nil)
        #expect(fields["dimensions"] == nil && fields["department"] == nil && fields["rightsAndReproduction"] == nil)
        for projection in [view,model] {
            let data = String(decoding:try JSONEncoder().encode(projection), as:UTF8.self)
            #expect(!data.contains("DP814405") && !data.contains("Unapproved external field"))
        }
    }

    @Test func sameTitleCannotSubstituteAnotherWorkOrGrantRights() async throws {
        let item = try request()
        for (key, bad) in [("objectID", CJ.number(2)), ("objectURL", CJ.string("https://example.invalid/334627"))] {
            var copy = fixture
            copy[key] = bad
            #expect(throws: ComponentAdapterError.invalid) { try item.detail(.object(copy), expected:"334627") }
        }
        for (key, change) in [("metadataDate", CJ.null), ("isPublicDomain", .bool(false)),
                              ("rightsAndReproduction", .string("Reserved")), ("primaryImageSmall", .string("")),
                              ("primaryImageSmall", .string("https://example.invalid/print.jpg"))] {
            var copy = fixture
            copy[key] = change
            let content = try response(.object(copy))
            let result = try await item.run { _,_,_ in content }
            #expect(result["items"]?.list.first?["openImage"] == .bool(false))
            #expect(result["items"]?.list.first?["objectURL"] == fixture["objectURL"])
            if key == "metadataDate" {
                #expect(result["status"] == .string("partial") && result["favoriteID"] == nil)
            }
        }
        for id in ["", "01", "1/2", "0", "١", "1?url", "99999999999"] {
            #expect(throws: ComponentAdapterError.invalid) { try request("object", id) }
        }
    }

    @Test func retryAndPartialFailuresNeverEraseOtherSelections() async throws {
        let item = try request()
        for (code, state) in [(404,"missing"),(408,"timeout"),(429,"rateLimited"),(503,"rateLimited"),(500,"unavailable")] {
            let result = try await item.run { _,_,_ in
                ServiceResponse(status:code, headers:code == 429 ? ["retry-after":"12"] : [:], body:Data())
            }
            #expect(result["status"] == .string(state) && result["items"] == .array([]))
            if state == "rateLimited" { #expect(result["retryAfter"] == .number(code == 429 ? 12 : 5)) }
        }
        let timeout = try await item.run { _,_,_ in throw ServiceTransportError.timeout }
        let offline = try await item.run { _,_,_ in throw ServiceTransportError.connection }
        let redirect = try await item.run { _,_,_ in throw ServiceTransportError.redirect }
        #expect(redirect["status"] == .string("unavailable") && redirect["items"] == .array([]))
        #expect(timeout["status"] == .string("timeout") && offline["status"] == .string("offline"))
        await #expect(throws: ComponentAdapterError.denied) {
            try await item.run { _,_,_ in ServiceResponse(status:403, headers:[:], body:Data()) }
        }
        await #expect(throws: CancellationError.self) { try await item.run { _,_,_ in throw CancellationError() } }
        let next = try response(.object(fixture))
        let recovered = try await item.run { _,_,_ in next }
        #expect(recovered["status"] == .string("ok"))
    }

    @Test func grantMustMatchActualRecipient() throws {
        func grant(_ uses: Set<DataPurpose>, until: Date = .distantFuture) -> DataPurposeGrant {
            DataPurposeGrant(source:"test", expiresAt:until, platform:uses, user:uses,
                             resource:uses, selection:uses, sensitivity:uses)
        }
        #expect(Set(GroupS02.routes.map(\.operation)) == ["search","searchagent","object","objectagent","departments"])
        for route in GroupS02.routes {
            let agent = route.operation.hasSuffix("agent")
            let caller = agent ? "agent" : "view"
            let local: Bool? = agent ? true : nil
            let allowed: Set<DataPurpose> = agent ? [.display,.localModel] : [.display]
            try route.requireSelectedPurposes(grant(allowed), caller:caller, localModel:local)
            #expect(route.methods.isEmpty && route.scopes.isEmpty && !route.requiresResource)
            #expect(route.uses.isDisjoint(with:[.storage,.automation,.index,.vector]))
            for revoked in [nil, grant([]), grant(allowed, until:.distantPast)] {
                #expect(throws: ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(revoked, caller:caller, localModel:local)
                }
            }
            #expect(throws: ComponentAdapterError.denied) {
                try route.requireSelectedPurposes(grant(allowed), caller:"widget", localModel:nil)
            }
            #expect(throws: ComponentAdapterError.denied) {
                try route.requireSelectedPurposes(grant(allowed), caller:"agent", localModel:false)
            }
        }
    }
}
