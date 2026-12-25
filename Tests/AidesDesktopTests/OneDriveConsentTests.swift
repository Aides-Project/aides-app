import AidesCore
import Foundation
import XCTest
@testable import AidesDesktop

final class OneDriveConsentTests: XCTestCase {
    private typealias JSON = ComponentJSON
    private let base = ["openid","offline_access","User.Read"]
    private let endpoint = "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"

    private func list(_ values: [String]) -> JSON { .array(values.map(JSON.string)) }

    private var profile: JSON {
        .object(["id":.string("onedrive"),"origin":.string(ComponentStorageProfile.onedrive.origin),
                 "declaration":.string("onedrive"),"callbackPath":.string("/oauth/onedrive"),
                 "authorizationURL":.string(endpoint),"verifiesIdentity":.bool(true),
                 "scopes":list(ComponentStorageProfile.onedrive.permissions),
                 "externalScopes":list(base + ["Files.Read","Files.ReadWrite"])])
    }

    private func connector(_ ops: [JSON]) -> JSON {
        .object(["connections":.array([.object(["id":.string("onedrive"),"origin":profile["origin"]!])]),"operations":.array(ops)])
    }

    private func operation(_ id:String, _ action:String, _ callers:[String] = ["view"]) -> JSON {
        .object(["id":.string(id),"availability":list(callers),"connection":.string("onedrive"),
                 "execution":.object(["adapter":.string("host"),"version":.number(1),"action":.string(action),
                     "profile":.object(["id":.string("onedrive")]),
                     "capability":.string(id == "refresh" ? "sync" : "service")])])
    }

    func testActualOperationsAndBothCeilings() throws {
        let browse = operation("browse","read")
        let ops = connector([operation("browse","read",["view","agent"]),operation("preview","read"),
                             operation("mkdir","create"),operation("upload","create"),
                             operation("refresh","refresh",["automation"])])
        let consent = try XCTUnwrap(OneDriveConsent(profile))
        XCTAssertEqual(consent.offered(by:ops),ComponentStorageProfile.onedrive.permissions)
        XCTAssertEqual(consent.offered(by:connector([browse,operation("upload","create",["agent"]),
            operation("refresh","refresh"),operation("preview","create"),
            operation("move","update").updating("connection",.string("outlook"))])),["drive.read"])
        XCTAssertTrue(consent.offered(by:connector([operation("mkdir","create")])).isEmpty)
        let narrow = try XCTUnwrap(OneDriveConsent(profile.updating("scopes",list(["drive.read","drive.upload"]))))
        XCTAssertEqual(narrow.offered(by:ops),["drive.read"])
        let read = try XCTUnwrap(OneDriveConsent(profile.updating("externalScopes",list(base + ["Files.Read"]))))
        XCTAssertEqual(read.offered(by:ops),["drive.read","drive.download","drive.sync","drive.agent"])
        XCTAssertFalse(read.allows(["drive.read","drive.write"]))
        let write = try XCTUnwrap(OneDriveConsent(profile.updating("externalScopes",list(base + ["Files.ReadWrite"]))))
        XCTAssertFalse(write.allows(["drive.read"]))
        XCTAssertTrue(write.offered(by:connector([browse])).isEmpty)
        XCTAssertTrue(write.allows(["drive.read","drive.write"]))
        XCTAssertFalse(write.allows(["drive.read","drive.upload"]))
        XCTAssertFalse(write.allows(["drive.read","drive.write","drive.read"]))
    }

    func testGraphRegistrationIsNotInterchangeableWithMailOrOtherProfiles() {
        XCTAssertNotNil(OneDriveConsent(profile.updating("externalScopes",nil)))
        for key in ["id","declaration","callbackPath","origin","authorizationURL"] {
            XCTAssertNil(OneDriveConsent(profile.updating(key,.string("outlook"))))
        }
        XCTAssertNil(OneDriveConsent(profile.updating("verifiesIdentity",.bool(false))))
        for invalid in [base + ["Mail.Read"],base + ["Files.Read.All"],base + ["Files.Read","Files.Read"],
                        base + ["Files.Read","Mail.Send"],["Files.Read"]] {
            XCTAssertNil(OneDriveConsent(profile.updating("externalScopes",list(invalid))))
        }
    }

    func testBrowserRequestsExactlyTheSelectedTier() throws {
        func verifies(_ selected:[String], _ scopes:[String], _ response:JSON? = nil) throws -> Bool {
            var url = try XCTUnwrap(URLComponents(string:endpoint))
            url.queryItems = [.init(name:"scope",value:scopes.joined(separator:" ")),
                              .init(name:"code_challenge_method",value:"S256"),.init(name:"prompt",value:"select_account")]
            return OneDriveConsent.verifies(try XCTUnwrap(url.url),profile:profile,response:response ?? profile,
                fields:.object(["entry":.string("onedrive"),"scopes":list(selected)]))
        }
        let read = ["drive.read","drive.download","drive.agent","drive.sync"]
        let write = ["drive.read","drive.write","drive.upload"]
        XCTAssertTrue(try verifies(read,base + ["Files.Read"]))
        XCTAssertTrue(try verifies(write,base + ["Files.ReadWrite"]))
        XCTAssertFalse(try verifies(read,base + ["Files.ReadWrite"]))
        XCTAssertFalse(try verifies(write,base + ["Files.Read"]))
        XCTAssertFalse(try verifies(read,base + ["Files.Read","Mail.Read"]))
        XCTAssertFalse(try verifies(read,base + ["Files.Read","Files.Read"]))
        XCTAssertFalse(try verifies(read,base + ["Files.Read"],profile.updating("externalScopes",nil)))
        XCTAssertFalse(try verifies(read,base + ["Files.Read"],profile.updating("id",.string("outlook"))))
    }

    @MainActor func testRejectAmbiguousRootsAndRemovedAccountPermissions() async {
        let account = profile.updating("installation",.string("install")).updating("id",.string("account"))
            .updating("entry",.string("onedrive")).updating("method",.string("oauth"))
        func valid(_ roots:[JSON], _ scopes:[String]) -> Bool {
            let draft = BindingDraft(existing:.object(["connection":.string("account"),"installation":.string("install"),
                "entry":.string("onedrive"),"resources":.array(roots)]))
            return draft.validStorage(.onedrive,account:account.updating("scopes",list(scopes)),files:ComponentFileChoices())
        }
        let pair = JSON.string("D/Folder")
        XCTAssertTrue(valid([pair],["drive.read"]))
        XCTAssertFalse(valid([pair,.string("D/folder")],["drive.read"]))
        XCTAssertFalse(valid([pair,.null],["drive.read"]))
        XCTAssertFalse(valid([.string("D/ROOT")],["drive.read"]))
        XCTAssertFalse(valid([pair],["drive.upload"]))
    }
}
