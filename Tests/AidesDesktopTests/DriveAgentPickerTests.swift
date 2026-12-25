import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct DriveAgentPickerTests {
    typealias CJ = ComponentJSON
    let clientID = "456-agent.apps.googleusercontent.com"
    let path = "/oauth/googledriveagent-picker"

    @Test func noFallbackToViewRegistrationOrUnreviewedClients() {
        func profile(_ purpose: GoogleDrivePurpose) -> CJ {
            .object(["id":.string(purpose.rawValue),"origin":.string(purpose.origin),"declaration":.string(purpose.rawValue),
                "issuer":.string("https://accounts.google.com"),"authorizationURL":.string("https://accounts.google.com/o/oauth2/v2/auth"),
                "scopes":.array(purpose.scopes.sorted().map(CJ.string)),"callbackPath":.string("/oauth/" + purpose.rawValue),
                "verifiesIdentity":.bool(true),"drivePurpose":.string(purpose.rawValue),
                "externalScopes":.array(GoogleDrivePurpose.providerScopes.map(CJ.string)),
                "pickerEnabled":.bool(true),"pickerClientID":.string(clientID)])
        }
        func registration(_ value: CJ) -> String? {
            DriveAgentPickerScope.registration(.init(pairedCallbacks:true,profiles:[value],availability:"available"))
        }
        #expect(registration(profile(.agent)) == clientID)
        #expect(registration(profile(.view)) == nil)
        let legacy = ComponentAccountAccess(pairedCallbacks:true,
            profiles:[profile(.agent).updating("pickerClientID",nil)],availability:"available")
        let upgrade = ComponentAccountAccess.Failure.message(ComponentAccountAccess.Failure.upgrade,browser:true)
        #expect(DriveAgentPicker.unavailable(legacy) == upgrade)
        for purpose in GoogleDrivePurpose.allCases {
            #expect(purpose.unavailable(nil) == upgrade)
            #expect(purpose.unavailable("missingReview") != upgrade)
            #expect(purpose.unavailable("offline") == ExternalServiceState.offline.message)
            #expect(purpose.unavailable("available") != purpose.unavailable("missingReview"))
        }
        #expect(registration(profile(.agent).updating("pickerEnabled",nil)) == nil)
        #expect(registration(profile(.agent).updating("pickerClientID",nil)) == nil)
        #expect(registration(profile(.agent).updating("drivePurpose",.string("googledrive"))) == nil)
        #expect(L10n.lookup("Google Drive Agent file access",language:.simplifiedChinese) == "Google 云端硬盘智能体的文件访问权限")
    }

    enum Mode: CaseIterable { case submitted, denied, wrongClient, wrongPath, broaderScope, missingOptOut, wrongReceipt, stale, failed }

    @Test(arguments:Mode.allCases)
    func oneFileNoConnectionOrFurtherActions(_ mode: Mode) async throws {
        let area = UUID(), workspace = CJ.string(UUID().uuidString), flow = CJ.string(UUID().uuidString)
        let installation = UUID().uuidString
        let agent = GoogleDrivePurpose.agent
        let connector = CJ.object(["connections":.array([.object(["id":.string(agent.rawValue),"origin":.string(agent.origin)])])])
        let item = CJ.object(["id":.string(installation),"memberAreas":.array([.string(area.uuidString)]),
            "connectors":.object([agent.rawValue:connector])])
        let catalog = CJ.object(["workspaceID":workspace,"revision":.number(4),"memberships":.bool(true),
            "areaEnabled":.bool(true),"connections":.array([]),"installations":.array([item])])
        let state = String(repeating:"s",count:43)
        let permission = "https://www.googleapis.com/auth/drive.file"
        let target = path + "?state=" + state + (mode == .denied ? "&error=access_denied" :
            "&code=synthetic&scope=" + permission + "&picked_file_ids=shared-id&authuser=2")
        var calls = [String]()
        let client = ComponentClient(area:area) { input in
            if input["action"] == .string("catalog") { return catalog }
            #expect(input["action"] == .string("googleDriveAgentPickerFinish"))
            #expect(input["workspaceID"] == workspace && input["connection"] == nil && input["identity"] == nil)
            #expect(input["flow"] == flow && input["response"] == .string(target))
            calls.append("finish")
            if mode == .failed { throw URLError(.timedOut) }
            if mode == .denied { return .object(["denied":.bool(true)]) }
            if mode == .wrongReceipt { return .object(["submitted":.bool(true),"selectedID":.string("shared-id")]) }
            return .object(["submitted":.bool(true)])
        }
        await client.refresh()
        let scope = try #require(DriveAgentPickerScope(client:client,installation:installation,revision:4))
        #expect(DriveAgentPickerScope(client:client,installation:installation,revision:5) == nil)
        var port = 0
        let session = ComponentOAuthSession(current:{ true },begin:{ input in
            calls.append("start")
            #expect(input.filter({ $0.key != "port" }) == scope.fields && input["connection"] == nil)
            port = try #require(input["port"]?.intValue)
            let id = mode == .wrongClient ? "123-human.apps.googleusercontent.com" : clientID
            let callback = mode == .wrongPath ? "/oauth/googledrive-picker" : path
            let scopeValue = mode == .broaderScope ? permission + "%20openid" : permission
            let url = "https://accounts.google.com/o/oauth2/v2/auth?client_id=" + id +
                "&state=" + state + "&response_type=code&code_challenge_method=S256&code_challenge=" +
                String(repeating:"a",count:43) + "&redirect_uri=http://127.0.0.1:\(port)" + callback +
                "&scope=" + scopeValue + "&prompt=consent&trigger_onepick=true&allow_folder_selection=false" +
                (mode == .missingOptOut ? "" : "&include_granted_scopes=false") + "&access_type=online&allow_multiple=false"
            return .object(["authorization":.string(url),"flow":flow])
        },cancel:{ id in
            #expect(id == flow)
            calls.append("cancel")
        })
        var browser: Task<Void,Error>?
        let task = Task {
            try await scope.submit(client:client,registration:clientID,session:session) { _ in
                calls.append("open")
                if mode == .stale { client.invalidate() }
                let destination = "http://127.0.0.1:\(port)" + target
                browser = Task {
                    let session = URLSession(configuration:.ephemeral)
                    defer { session.invalidateAndCancel() }
                    for uri in [destination.replacingOccurrences(of:"agent-picker",with:"-picker"),destination] {
                        let (_,response) = try await session.data(from:#require(URL(string:uri)))
                        #expect((response as? HTTPURLResponse)?.statusCode == (uri == destination ? 200 : 400))
                    }
                }
                return true
            }
        }
        switch mode {
        case .submitted,.denied:
            #expect(try await task.value == (mode == .submitted))
            #expect(calls == ["start","open","finish"])
        default:
            await #expect(throws:(any Error).self) { try await task.value }
            if mode == .stale { #expect(calls == ["start","open","cancel"]) }
            else if mode == .failed || mode == .wrongReceipt { #expect(calls == ["start","open","finish","cancel"]) }
            else { #expect(calls == ["start","cancel"]) }
        }
        try await browser?.value
    }
}
