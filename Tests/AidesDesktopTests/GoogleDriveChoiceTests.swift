import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct GoogleDriveChoiceTests {
    typealias CJ = ComponentJSON
    typealias Scope = GoogleDriveChoiceScope
    typealias Page = GoogleDriveChoicePage
    let row = CJ.object(["id":.string("Fi_Le"),"title":.string("Report"),"type":.string("file")])

    @Test func authorizedPagesPreserveDistinctIDsAndRejectInvalidRowsAndOffsets() throws {
        let other = row.updating("id",.string("fi_le")).updating("driveID",.string("shared"))
            .updating("type",.string("folder"))
        let response = CJ.object(["status":.string("partial"),"items":.array([row,other]),"next":.number(12)])
        let page = try Page(response,offset:10,selectedID:nil)
        #expect(page.status == .partial && page.next == 12 && page.items.map(\.id) == ["Fi_Le","fi_le"])
        #expect(page.items.last?.folder == true && page.items.last?.driveID == "shared")
        for item in [row.updating("id",.string("root")), row.updating("id",.string("../other")),
                     row.updating("title",.string("bad\u{202E}name")), row.updating("type",.string("link")),
                     row.updating("driveID",.string("/other")), row] {
            #expect(throws:ServerError.self) {
                try Page(response.updating("items",.array([row,item])),offset:10,selectedID:nil)
            }
        }
        for bad in [response.updating("next",.number(10)),response.updating("next",.number(13)),
                    response.updating("status",.string("restricted")),response.updating("status",.string("unknown"))] {
            #expect(throws:ServerError.self) { try Page(bad,offset:10,selectedID:nil) }
        }
        let single = CJ.object(["status":.string("ok"),"items":.array([row])])
        #expect(throws:ServerError.self) { try Page(single,offset:0,selectedID:"fi_le") }
        for status in ["empty","unavailable","rateLimited","restricted"] {
            let value = CJ.object(["status":.string(status),"items":.array([])])
            #expect(try Page(value,offset:0,selectedID:nil).status.rawValue == status)
        }
    }

    @Test func missingRegistrationBlocksPickerAndAgentDoesNotSubstituteForManualAccess() {
        let profile = CJ.object(["id":.string("googledrive"),"declaration":.string("googledrive"),
            "origin":.string("https://www.googleapis.com"),"drivePurpose":.string("googledrive"),
            "scopes":.array(ComponentStorageProfile.googledrive.permissions.sorted().map(CJ.string)),
            "pickerEnabled":.bool(true),"verifiesIdentity":.bool(true),"callbackPath":.string("/oauth/googledrive"),
            "issuer":.string("https://accounts.google.com"),"authorizationURL":.string("https://accounts.google.com/o/oauth2/v2/auth"),
            "externalScopes":.array([.string("https://www.googleapis.com/auth/drive.file"),.string("openid")])])
        func check(_ provider: CJ, _ status: String = "available") -> Scope.Availability {
            Scope.availability(.init(pairedCallbacks:true,profiles:[provider],availability:status))
        }
        #expect(check(profile) == .picker)
        #expect(check(profile.updating("pickerEnabled",nil)) == .authorizedOnly)
        #expect(check(profile.updating("drivePurpose",.string("googledriveagent"))) == .unavailable)
        #expect(check(profile,"missingReview") == .unavailable)
        #expect(check(profile,"untrustedComponent") == .unavailable)
    }

    enum Mode: CaseIterable { case picked, denied, changedAccount, stale, lostReceipt, wrongID, blockedBrowser, cancelled }

    @Test(arguments:Mode.allCases)
    func pickerUsesInitiatingLoopbackAndRevalidatesWithExistingConnection(_ mode: Mode) async throws {
        let area = UUID(), workspace = CJ.string(UUID().uuidString), flow = CJ.string(UUID().uuidString)
        let installation = CJ.string(UUID().uuidString), connection = CJ.string(UUID().uuidString)
        let entry = CJ.string("googledrive"), origin = CJ.string("https://www.googleapis.com")
        let service = CJ.object(["connections":.array([.object(["id":entry,"origin":origin])]),
            "operations":.array([.object(["connection":entry,"execution":.object(["adapter":.string("host")])])])])
        let account = CJ.object(["id":connection,"installation":installation,"entry":entry,"declaration":entry,
            "method":.string("oauth"),"origin":origin,"scopes":.array([.string("drive.list")])])
        let item = CJ.object(["id":installation,"memberAreas":.array([.string(area.uuidString)]),
            "connectors":.object(["googledrive":service])])
        let binding = CJ.object(["installation":installation,"kind":.string("connector"),"entry":entry,
            "connection":connection,"area":.string(area.uuidString)])
        let catalog = CJ.object(["workspaceID":workspace,"revision":.number(4),"memberships":.bool(true),
            "areaEnabled":.bool(true),"connections":.array([account]),"installations":.array([item])])
        let state = String(repeating:"s",count:43)
        let path = "/oauth/googledrive-picker"
        let permission = "https://www.googleapis.com/auth/drive.file"
        let target = path + "?state=" + state + (mode == .denied ? "&error=access_denied" :
            "&code=synthetic&scope=" + permission + "&picked_file_ids=Fi_Le")
        var calls = [String]()
        var live = true
        let client = ComponentClient(area:area) { input in
            if input["action"] == .string("catalog") { return catalog }
            #expect(input["workspaceID"] == workspace && input["installation"] == installation && input["connection"] == connection)
            #expect(input["revision"] == .number(4) && input["area"] == .string(area.uuidString))
            #expect(input["hostCapabilities"] == HostCapability.advertisement)
            if input["action"] == .string("googleDrivePickerFinish") {
                calls.append("finish")
                #expect(input["flow"] == flow && input["response"] == .string(target))
                if mode == .lostReceipt { throw URLError(.timedOut) }
                if mode == .denied { return .object(["denied":.bool(true)]) }
                return .object(["selectedID":.string(mode == .wrongID ? "fi_le" : "Fi_Le")])
            }
            #expect(input["action"] == .string("googleDriveChoices"))
            #expect(input["selectedID"] == .string("Fi_Le") && input["response"] == nil && input["flow"] == nil)
            calls.append("verify")
            return .object(["status":.string("ok"),"items":.array([row])])
        }
        await client.refresh()
        let scope = try #require(Scope(client:client,binding:binding,revision:4))
        #expect(Scope(client:client,binding:binding.updating("area",.string(UUID().uuidString)),revision:4) == nil)
        #expect(Scope(client:client,binding:binding.updating("connection",.string(UUID().uuidString)),revision:4) == nil)
        #expect(Scope(client:client,binding:binding,revision:5) == nil)
        var port = 0
        let session = ComponentOAuthSession(current:{ live },begin:{ input in
            calls.append("start")
            #expect(input.filter({ $0.key != "port" }) == scope.fields)
            port = try #require(input["port"]?.intValue)
            let url = "https://accounts.google.com/o/oauth2/v2/auth?client_id=123-test.apps.googleusercontent.com" +
                "&state=" + state + "&response_type=code&code_challenge_method=S256&code_challenge=" +
                String(repeating:"a",count:43) + "&redirect_uri=http://127.0.0.1:\(port)" + path +
                "&scope=" + permission + "&prompt=consent&trigger_onepick=true&allow_folder_selection=true"
            return .object(["authorization":.string(url),"flow":flow])
        },cancel:{ id in
            #expect(id == flow)
            calls.append("cancel")
        })
        var browser: Task<Void,Error>?
        let task = Task {
            try await scope.pick(client,session:session) { _ in
                calls.append("open")
                if mode == .blockedBrowser { return false }
                if mode == .changedAccount { live = false }
                if mode == .stale { client.invalidate() }
                if mode == .cancelled { withUnsafeCurrentTask { $0?.cancel() }; return true }
                let path = "http://127.0.0.1:\(port)" + target
                browser = Task {
                    let session = URLSession(configuration:.ephemeral)
                    defer { session.invalidateAndCancel() }
                    let (_,response) = try await session.data(from:#require(URL(string:path)))
                    #expect((response as? HTTPURLResponse)?.statusCode == 200)
                }
                return true
            }
        }
        if mode == .picked || mode == .denied {
            let result = try await task.value
            #expect(result?.items.first?.id == (mode == .picked ? "Fi_Le" : nil))
            #expect(calls == (mode == .picked ? ["start","open","finish","verify"] : ["start","open","finish"]))
        } else {
            await #expect(throws:(any Error).self) { try await task.value }
            let submitted = mode == .lostReceipt || mode == .wrongID
            #expect(calls == (submitted ? ["start","open","finish","cancel"] : ["start","open","cancel"]))
        }
        try await browser?.value
    }
}
