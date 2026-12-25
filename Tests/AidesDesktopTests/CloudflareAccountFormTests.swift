import AidesCore
import XCTest
@testable import AidesDesktop

@MainActor
final class CloudflareAccountFormTests: XCTestCase {
    private let subject = String(repeating:"0a",count:16)
    private let choices: [ComponentJSON] = [.object(["id":.string("cloudflare"), "origin":.string(CloudflareConnection.origin)])]
    private let offered = ["account.read","zone.read","dns.read"]

    private func fields(_ draft: ComponentAccountDraft, replacing: ComponentJSON? = nil) -> [String:ComponentJSON]? {
        draft.fields(installation:"a",entry:"cloudflare",choices:choices,replacing:replacing,allowedOAuthScopes:offered)
    }

    func testMethodChangeClearsBroaderTokenPermissionsAndDoesNotInventIdentity() throws {
        var draft = ComponentAccountDraft(name:"Demo",declaration:"cloudflare",subject:subject)
        draft.selectCloudflareMethod("token")
        XCTAssertEqual(try XCTUnwrap(fields(draft))["scopes"],.array([.string("zone.read")]))
        draft.scopeText += ", dns.read, dns.write"
        draft.limited = true
        draft.selectCloudflareMethod("oauth")
        let request = try XCTUnwrap(fields(draft))
        XCTAssertEqual(request["subject"],.string(subject))
        XCTAssertFalse(draft.limited)
        XCTAssertEqual(request["scopes"],.array([.string("account.read"),.string("zone.read")]))
        XCTAssertNil(request["secret"])
        XCTAssertNil(request["endpoint"])
        for scopes in ["", "zone.read", "account.read", "account.read,zone.read,dns.write", "account.read,zone.read,zone.read"] {
            draft.scopeText = scopes
            XCTAssertNil(fields(draft))
        }
        draft.selectCloudflareMethod("token")
        draft.endpoint = "https://example.invalid"
        XCTAssertNil(fields(draft))
        draft.endpoint = ""
        for invalid in [subject.uppercased(),subject + "0",String(subject.dropLast()),"oauth",""] {
            draft.subject = invalid
            XCTAssertNil(fields(draft))
        }
    }

    func testTokenRotationDoesNotExpandAndTestingDoesNotAssertOwnership() {
        let account = ComponentJSON.object(["id":.string("old"),"installation":.string("a"),
            "entry":.string("cloudflare"),"declaration":.string("cloudflare"),"origin":.string(CloudflareConnection.origin),
            "method":.string("token"),"scopes":.array([.string("zone.read")])])
        var draft = ComponentAccountDraft(scopeText:"zone.read")
        XCTAssertEqual(fields(draft,replacing:account)?["connection"],.string("old"))
        draft.scopeText += ",dns.read"
        XCTAssertNil(fields(draft,replacing:account))
        draft.selectCloudflareMethod("oauth")
        XCTAssertNil(fields(draft,replacing:account))
        XCTAssertFalse(CloudflareConnection.validToken("has whitespace"))
        XCTAssertEqual(CloudflareConnection.testMessage(.verified,account:account),
                       L10n.text("The API token is active. Account, zone and DNS access have not been verified."))
        XCTAssertNotEqual(CloudflareConnection.testMessage(.verified,account:account),ComponentAccountReview.Result.verified.message)
    }

    func testBrowserScopesMatchActualChoiceNotReviewedCeiling() throws {
        let profile = ComponentJSON.object(["id":.string("cloudflare"),"declaration":.string("cloudflare"),
            "origin":.string(CloudflareConnection.origin),"authorizationURL":.string(CloudflareConnection.authorization),
            "callbackPath":.string("/oauth/cloudflare"),"verifiesIdentity":.bool(false),
            "scopes":.array(offered.map(ComponentJSON.string)),
            "externalScopes":.array(["account-settings.read","dns.read","offline_access","zone.read"].map(ComponentJSON.string))])
        XCTAssertTrue(CloudflareConnection.validProfile(profile))
        XCTAssertFalse(CloudflareConnection.validProfile(profile.updating("verifiesIdentity",.bool(true))))
        XCTAssertFalse(CloudflareConnection.validProfile(profile.updating("callbackPath",.string("/oauth/other"))))
        XCTAssertFalse(CloudflareConnection.validProfile(profile.updating("externalScopes",.array([]))))
        var draft = ComponentAccountDraft(name:"Demo",declaration:"cloudflare",subject:subject)
        draft.selectCloudflareMethod("oauth")
        func verify(_ query: String) throws {
            let url = try XCTUnwrap(URL(string:CloudflareConnection.authorization + "?scope=" + query))
            try CloudflareConnection.verify(url:url,profile:profile,response:profile,fields:XCTUnwrap(fields(draft)))
        }
        let minimum = "account-settings.read%20offline_access%20zone.read"
        try verify(minimum)
        XCTAssertThrowsError(try verify("account.read%20offline_access%20zone.read"))
        XCTAssertThrowsError(try verify(minimum + "&scope=dns.read"))
        XCTAssertThrowsError(try verify(minimum + "%20dns.read"))
        draft.scopeText += ",dns.read"
        try verify(minimum + "%20dns.read")
        XCTAssertThrowsError(try verify(minimum))
    }
}
