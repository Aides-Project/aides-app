import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct GoogleDriveSelectionTests {
    typealias CJ = ComponentJSON

    @Test func accountChangesAndSingleFileRootsCannotInheritUploadOrSavePermissions() async throws {
        let area = UUID(), installation = CJ.string(UUID().uuidString), connection = UUID().uuidString
        let service = CJ.object(["connections":.array([.object(["id":.string("googledrive"),
            "origin":.string("https://www.googleapis.com")])]),"operations":.array([.object([
                "connection":.string("googledrive"),"execution":.object(["adapter":.string("host")])])])])
        let account = CJ.object(["id":.string(connection),"entry":.string("googledrive"),"declaration":.string("googledrive"),
            "installation":installation,"method":.string("oauth"),"origin":.string("https://www.googleapis.com"),
            "scopes":.array(ComponentStorageProfile.googledrive.permissions.map(CJ.string))])
        let item = CJ.object(["id":installation,"memberAreas":.array([.string(area.uuidString)]),
            "connectors":.object(["googledrive":service])])
        let page = CJ.object(["workspaceID":.string(UUID().uuidString),"revision":.number(3),"memberships":.bool(true),
            "areaEnabled":.bool(true),"connections":.array([account]),"installations":.array([item])])
        let resource = CJ.string("RealItemID")
        let selected = CJ.object(["title":.string("Sample"),"id":resource,"type":.string("folder")])
        let client = ComponentClient(area:area) { input in
            if input["action"] == .string("catalog") { return page }
            #expect(input["action"] == .string("googleDriveChoices") && input["selectedID"] == resource)
            return .object(["status":.string("ok"),"items":.array([selected])])
        }
        await client.refresh()
        let source = CJ.object(["resource":resource,"actions":.array([.string("list"),.string("read")])])
        let output = CJ.object(["resource":resource,"actions":.array([.string("create")])])
        let binding = CJ.object(["kind":.string("connector"),"installation":installation,"entry":.string("googledrive"),
            "connection":.string(connection),"area":.string(area.uuidString),"resources":.array([resource]),
            "fileSelections":.object(["source":source,"output":output])])
        var files = ComponentFileChoices()
        var draft = BindingDraft(existing:binding)
        let scope = try #require(GoogleDriveChoiceScope(client:client,binding:binding,revision:3))
        let folder = try GoogleDriveSelection(scope:scope,item:.init(selected))
        let file = try GoogleDriveSelection(scope:scope,item:.init(selected.updating("type",.string("file"))))
        #expect(folder.roles(account) == ["source","output"] && file.roles(account) == ["output"])
        #expect(folder.matches(scope,binding:binding))
        try await folder.verify(client)
        await #expect(throws:ServerError.self) { try await file.verify(client) }
        func canUse(_ names: [String]) -> Bool {
            let value = binding.updating("operations",.array(names.map(CJ.string)))
            return folder.problem(value,files:files) == nil
        }
        #expect(!canUse(["list","upload"]) && !canUse(["browse","upload"]))
        #expect(canUse(["browse","list","read","upload"]))
        #expect(!canUse(["browse","export"]) && canUse(["browse","list","download","export"]))
        files.removed = ["output"]
        #expect(!canUse(["browse","list","download","export"]) && canUse(["browse","preview"]))
        #expect(file.problem(binding.updating("operations",.array([.string("browse"),.string("upload")])),files:files) != nil)
        files.removed = ["source"]
        #expect(!canUse(["browse","list","read","upload"]))
        files.removed = ["source","output"]
        #expect(canUse(["browse","upload","download"]))
        #expect(!canUse(["browse","upload","read","list"]))
        #expect(!canUse(["browse","export","list"]))
        draft.selectStorage(.googledrive,account:connection,folder:"realitemid",files:&files)
        #expect(!folder.matches(scope,binding:draft.value) && files.removed == ["source","output"])
        draft.selectStorage(.googledrive,account:UUID().uuidString,files:&files)
        #expect(draft.value.strings("resources").isEmpty && draft.value.strings("operations").isEmpty)
        client.invalidate()
        await #expect(throws:CancellationError.self) { try await folder.verify(client) }
    }
}
