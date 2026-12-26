#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupXeroAuthTests {
    let client = String(repeating:"A",count:32)
    let scopes: Set<String> = ["openid","offline_access","accounting.invoices.read"]

    @Test func requireAUniqueAccountingTenant() throws {
        let tenant = UUID(), identifier = UUID()
        let org: CJ = .object(["tenantId":.id(tenant),"id":.id(identifier),"tenantType":.string("ORGANISATION")])
        let practice: CJ = .object(["tenantId":.id(UUID()),"id":.id(UUID()),"tenantType":.string("PRACTICE")])
        try XeroGrant.requireOrganisation(.array([practice,org]))
        for invalid: CJ in [.array([]),.array([practice]),.array([org,org]),.array([org,.object([:])]),
                             .array([org,.object(["tenantId":.id(tenant),"id":.id(UUID()),"tenantType":.string("ORGANISATION")])]),
                             .array([org,.object(["tenantId":.id(UUID()),"id":.id(identifier),"tenantType":.string("ORGANISATION")])])] {
            #expect(throws:ComponentAdapterError.denied) { try XeroGrant.requireOrganisation(invalid) }
        }
    }

    @Test func refuseAmbiguousOrExpandedGrants() throws {
        let now = Int(Date.now.timeIntervalSince1970)
        func reply(_ change: [String:CJ] = [:]) throws -> [String:CJ] {
            var claims: [String:CJ] = ["iss":.string(XeroGrant.issuer),"client_id":.string(client),
                "sub":.string(String(repeating:"b",count:32)),"aud":.string(XeroGrant.issuer + "/resources"),
                "scope":.array(scopes.map(CJ.string)),"exp":.int(now+1800),"nbf":.int(now)]
            claims.merge(change) { _,new in new }
            let payload = try JSONEncoder().encode(claims).base64EncodedString()
                .replacingOccurrences(of:"=",with:"").replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_")
            return ["access_token":.string("header." + payload + ".synthetic"),"token_type":.string("Bearer"),
                    "refresh_token":.string("rotation_one"),"expires_in":.int(1800)]
        }
        try XeroGrant.check(.object(reply()),client:client,requested:scopes)
        for change: [String:CJ] in [["iss":.string("https://identity.invalid")],["sub":.string("somebody")],
                                     ["client_id":.string("another")],["exp":.int(now)],["nbf":.int(now+200)],
                                     ["aud":.string("other")],["scope":.string("openid")],
                                     ["scope":.array((scopes.map(CJ.string) + [.string("accounting.invoices")]))]] {
            let input = try reply(change)
            #expect(throws:ComponentAdapterError.denied) { try XeroGrant.check(.object(input),client:client,requested:scopes) }
        }
        for (key,value) in ["scope":"openid","refresh_token":"","token_type":"MAC","access_token":"opaque"] {
            var input = try reply()
            input[key] = .string(value)
            #expect(throws:ComponentAdapterError.denied) { try XeroGrant.check(.object(input),client:client,requested:scopes) }
        }
    }
}
#endif
