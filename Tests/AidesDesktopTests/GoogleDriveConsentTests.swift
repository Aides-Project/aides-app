import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct GoogleDriveConsentTests {
    typealias JSON = ComponentJSON

    @Test(arguments:GoogleDrivePurpose.allCases)
    func explicitPurposeAndExactPermissions(_ purpose: GoogleDrivePurpose) throws {
        let id = purpose.rawValue
        let base = "https://accounts.google.com/o/oauth2/v2/auth"
        let choice = JSON.object(["id":.string(id),"origin":.string(purpose.origin)])
        let profile = JSON.object(["id":.string(id),"origin":.string(purpose.origin),"declaration":.string(id),
            "issuer":.string("https://accounts.google.com"),"authorizationURL":.string(base),
            "scopes":.array(purpose.scopes.sorted().map(JSON.string)),"callbackPath":.string("/oauth/" + id),
            "verifiesIdentity":.bool(true),"drivePurpose":.string(id),
            "externalScopes":.array(GoogleDrivePurpose.providerScopes.map(JSON.string))])
        var access = ComponentAccountAccess(pairedCallbacks:true,profiles:[profile],availability:"available")
        #expect(access.profile(entry:id,choice:choice,standard:false) == profile)
        access.availability = "missingReview"
        #expect(access.profile(entry:id,choice:choice,standard:false) == nil)
        #expect(!purpose.validProfile(profile.updating("drivePurpose",.string("alias"))))
        #expect(!purpose.validProfile(profile.updating("scopes",.array([.string("drive.cloud")]))))
        #expect(L10n.lookup("Google Drive · Local Agent",language:.simplifiedChinese) == "Google 云端硬盘 · 本地智能体")

        let client = purpose == .view ? "123-human.apps.googleusercontent.com" : "456-agent.apps.googleusercontent.com"
        let authorization = base + "?scope=https://www.googleapis.com/auth/drive.file%20openid" +
            "&response_type=code&client_id=" + client + "&redirect_uri=http://127.0.0.1:50123/oauth/" + id +
            "&state=" + String(repeating:"s",count:43) + "&code_challenge=" + String(repeating:"a",count:43) +
            "&code_challenge_method=S256&include_granted_scopes=false&access_type=offline&prompt=select_account%20consent"
        func verify(_ url: String) throws -> URL {
            let challenge = profile.updating("authorization",.string(url)).updating("pickerClientID",.string(client))
            return try ComponentAccountAccess.verifiedAuthorization(challenge,profile:profile)
        }
        #expect(try verify(authorization).host == "accounts.google.com")
        for invalid in [authorization + "&scope=openid",authorization + "&trigger_onepick=true",
                        authorization.replacingOccurrences(of:client,with:"789-other.apps.googleusercontent.com"),
                        authorization.replacingOccurrences(of:"drive.file",with:"drive"),
                        authorization.replacingOccurrences(of:"false",with:"true")] {
            #expect(throws:ComponentAccountAccess.Failure.self) { try verify(invalid) }
        }

        var draft = ComponentAccountDraft()
        draft.declaration = id
        draft.name = "Example"
        draft.method = "oauth"
        draft.scopeText = purpose.required.sorted().joined(separator:", ")
        func payload() -> [String:JSON]? {
            draft.fields(installation:"fixture",entry:id,choices:[choice],replacing:nil,
                         allowedOAuthScopes:purpose.scopes.sorted(),verifiesIdentity:true)
        }
        #expect(payload()?["drivePurpose"] == .string(id))
        #expect(payload()?["subject"] == .string("oauth"))
        draft.scopeText += ", drive.cloud"
        #expect(payload() == nil)
    }

    @Test func agentBindingIsLocalAndExplicit() {
        let agent = GoogleDrivePurpose.agent
        let id = agent.rawValue
        let operations = ["find","details","extract","upload"].map { action in
            JSON.object(["id":.string(action),"connection":.string(id),"availability":.array([.string("agent")]),
                         "execution":.object(["profile":.object(["id":.string(id)])])])
        }
        let connector = JSON.object(["operations":.array(operations)])
        let account = JSON.object(["entry":.string(id),"method":.string("oauth"),"origin":.string(agent.origin),
                                   "installation":.string("fixture"),"declaration":.string(id)])
        func permitted(_ scopes: Set<String>) -> Set<String> {
            GoogleDrivePurpose.agentActions(connector,account.updating("scopes",.array(scopes.map(JSON.string))),
                                            installation:"fixture")
        }
        #expect(permitted(agent.required) == ["find","details"])
        #expect(permitted(agent.scopes) == ["find","details","extract"])
        #expect(permitted(agent.scopes.union(["drive.cloud"])).isEmpty)
        #expect(permitted(GoogleDrivePurpose.view.scopes).isEmpty)
    }
}
