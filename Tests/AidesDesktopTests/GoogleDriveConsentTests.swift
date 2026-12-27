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
        #expect(GoogleDrivePurpose.view.title != GoogleDrivePurpose.agent.title)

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
        let discovered = profile.updating("pickerClientID",.string(client))
        let swapped = authorization.replacingOccurrences(of:client,with:"789-other.apps.googleusercontent.com")
        for response in [profile, profile.updating("pickerClientID",.string("789-other.apps.googleusercontent.com"))] {
            let challenge = response.updating("authorization",.string(swapped))
            #expect(throws:ComponentAccountAccess.Failure.self) {
                try ComponentAccountAccess.verifiedAuthorization(challenge,profile:discovered)
            }
        }
        let challenge = discovered.updating("authorization",.string(authorization))
        #expect(try ComponentAccountAccess.verifiedAuthorization(challenge,profile:discovered).host == "accounts.google.com")
        let other = purpose == .view ? GoogleDrivePurpose.agent : .view
        let identity = UUID()
        let existing = profile.updating("identities",.array([.object(["id":.string(identity.uuidString),"name":.string("Example")])]))
        var fields = ["entry":JSON.string(id),"declaration":.string(id),"origin":.string(purpose.origin),
                      "method":.string("oauth"),"subject":.string("oauth")]
        let wrong = existing.updating("id",.string(other.rawValue)).updating("origin",.string(other.origin))
        #expect(!ComponentSignInIdentity.attach(identity,recovery:nil,profile:wrong,to:&fields))
        #expect(ComponentSignInIdentity.attach(identity,recovery:nil,profile:existing,to:&fields))
        #expect(fields["identity"] == .string(identity.uuidString) && fields["subject"] == .string("oauth"))
        #expect(fields["secret"] == nil)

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
        draft.subject = "1234567890"
        #expect(payload() == nil)
        draft.subject = ""
        let baseOperation = purpose == .view ? "browse" : "find"
        let readOperation = purpose == .view ? "preview" : "extract"
        let service = JSON.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                                   "profile":.object(["id":.string(id)]),"action":.string("read")])
        let action = JSON.object(["id":.string(baseOperation),"execution":service,"connection":.string(id),
                                  "availability":.array([.string(purpose == .view ? "view" : "agent")])])
        let read = action.updating("id",.string(readOperation))
        let upload = action.updating("id",.string("upload")).updating("execution",service.updating("action",.string("create")))
        let export = upload.updating("id",.string("export"))
        func offered(_ operations: [JSON]) -> [String] {
            purpose.offered(profile,connector:.object(["connections":.array([choice]),"operations":.array(operations)]))
        }
        let limited = profile.updating("scopes",.array(purpose.required.sorted().map(JSON.string)))
        let full = JSON.object(["connections":.array([choice]),"operations":.array([action,read,upload,export])])
        #expect(purpose.offered(limited,connector:full) == purpose.required.sorted())
        #expect(offered([read,upload]).isEmpty)
        #expect(offered([action]) == purpose.required.sorted())
        #expect(Set(offered([action,read])) == purpose.required.union(["drive.read"]))
        #expect(Set(offered([action,read,upload,export])) == purpose.scopes)
        for invalid in [read.updating("connection",.string(other.rawValue)),
                        read.updating("availability",.array([.string("automation")])),
                        read.updating("execution",service.updating("action",.string("create"))),
                        read.updating("execution",service.updating("adapter",.string("other")))] {
            #expect(offered([action,invalid]) == purpose.required.sorted())
        }
        draft.scopeText += ", drive.read"
        #expect(draft.fields(installation:"fixture",entry:id,choices:[choice],replacing:nil,
            allowedOAuthScopes:offered([action]),verifiesIdentity:true) == nil)

        draft.scopeText += ", drive.cloud"
        #expect(payload() == nil)
    }

    @Test func agentBindingIsLocalAndExplicit() {
        let agent = GoogleDrivePurpose.agent
        let id = agent.rawValue
        let operations = ["find","details","extract","upload"].map { action in
            JSON.object(["id":.string(action),"connection":.string(id),"availability":.array([.string("agent")]),
                         "execution":.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                                               "action":.string("read"),"profile":.object(["id":.string(id)])])])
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
