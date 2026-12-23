import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentStorageBindingTests {
    typealias Profile = ComponentStorageProfile

    private func account(_ profile: Profile, _ scopes: [String], id: String = "one") -> ComponentJSON {
        .object(["id":.string(id),"name":.string("Studio"),"installation":.string("I"),"entry":.string(profile.rawValue),
                 "declaration":.string(profile.rawValue),"method":.string(profile.method),"origin":.string(profile.origin),
                 "scopes":.array(scopes.map(ComponentJSON.string))])
    }

    private func operations(_ profile: Profile) -> [ComponentJSON] {
        let actions = ["upload":"create","mkdir":"create","copy":"create","rename":"update","move":"update","replace":"update",
                       "download":profile == .onedrive ? "create" : "read","refresh":"refresh"]
        let names = ["browse","details","preview","download","mkdir","upload","rename","move","copy","replace","refresh",
                     "snapshot","recent","inspect","versions","capabilities","unexpected"]
        var ops = names.map { id in
            ComponentJSON.object(["id":.string(id),"connection":.string(profile.rawValue),
                "execution":.object(["adapter":.string("host"),"version":.number(1),
                    "profile":.object(["id":.string(profile.rawValue)]),
                    "capability":.string(id == "refresh" ? "sync" : "service"),"action":.string(actions[id] ?? "read")])])
        }
        ops += ["list","read","preview","create","update","delete"].map { action in
            ComponentJSON.object(["id":.string("file" + action),"availability":.array([.string("view")]),
                "execution":.object(["adapter":.string("host"),"version":.number(1),"capability":.string("file"),"action":.string(action)])])
        }
        return ops
    }

    @Test func scopedOperationsAndFileRolesAreIndependent() {
        let drive = Profile.onedrive, dav = Profile.webdav
        let read = account(drive,["drive.read"])
        let download = account(drive,["drive.read","drive.download"])
        let upload = account(drive,["drive.read","drive.write","drive.upload"])
        let browse = account(dav,["dav.list"])
        let access = account(dav,["dav.list","dav.read","dav.sync"])
        let write = account(dav,["dav.list","dav.create","dav.move"])
        let all = account(dav,dav.permissions)
        #expect(drive.fileRoles(read).isEmpty && drive.fileRoles(download) == ["output"] && drive.fileRoles(upload) == ["source"])
        #expect(dav.fileRoles(access) == ["output"] && dav.fileRoles(write).isEmpty && dav.fileRoles(all) == ["output","source"])
        #expect(drive.permitted(operations(drive),account:read) == ["browse","details","versions","recent"])
        #expect(drive.permitted(operations(drive),account:download) == ["browse","details","versions","recent","preview","download","filelist"])
        #expect(drive.permitted(operations(drive),account:upload) ==
            ["browse","details","versions","recent","mkdir","move","rename","upload","filelist","fileread"])
        #expect(dav.permitted(operations(dav),account:browse) == ["browse","inspect","capabilities"])
        #expect(dav.permitted(operations(dav),account:access) ==
            ["browse","inspect","capabilities","download","refresh","snapshot","filelist","filepreview","filecreate"])
        #expect(dav.permitted(operations(dav),account:write) == ["browse","inspect","capabilities","copy","move","mkdir"])
        #expect(dav.permitted(operations(dav),account:all) ==
            ["browse","inspect","capabilities","copy","move","mkdir","download","upload","replace","refresh","snapshot",
             "filelist","filepreview","filecreate","fileread"])
        #expect(dav.permitted(operations(dav),account:download).isEmpty)
        #expect(!dav.allowsCloud(access) && dav.allowsCloud(all))
        #expect(!drive.allowsCloud(upload) && drive.allowsCloud(account(drive,["drive.read","drive.agent"])))
        let rows = [read,read.updating("installation",.string("other")),browse,read.updating("entry",.string("outlook"))]
        #expect(drive.accounts(in:rows,installation:"I") == [read])
        #expect(dav.accounts(in:rows,installation:"I") == [browse])
    }

    @Test func folderIdentifiersAreCaseSensitiveAndNeverImplicit() {
        let drive = Profile.onedrive
        #expect(drive.acceptsResources(["b!Drive-1/Folder_A=1"]))
        for invalid in [[],["D/F","D/G"],["D/ROOT"],["D//F"],["/F"],["D/"],["D/%2e"],["D/F "],["D/" + String(repeating:"a",count:201)]] {
            #expect(!drive.acceptsResources(invalid))
        }
        #expect(Profile.webdav.acceptsResources(["dav"]) && !Profile.webdav.acceptsResources(["D/F"]))
    }

    @Test func changingAccountOrFolderRevokesPinsAndOperations() {
        let drive = Profile.onedrive
        let row = account(drive,drive.permissions)
        let grants = ComponentJSON.object(["source":.object(["resource":.string("D/F"),"actions":.array([.string("read")])]),
            "output":.object(["resource":.string("D/F"),"actions":.array([.string("create")])])])
        var draft = BindingDraft(existing:.object(["installation":.string("I"),"entry":.string("onedrive"),
            "connection":.string("one"),"operations":.array([.string("upload")]),"eligible":.bool(true),
            "resources":.array([.string("D/F")]),"fileSelections":grants]))
        var files = ComponentFileChoices()
        #expect(draft.validStorage(drive,account:row,files:files))
        #expect(!draft.validStorage(drive,account:row.updating("installation",.string("other")),files:files))
        draft.selectStorage(drive,account:"one",files:&files)
        #expect(draft.value.flag("eligible") && files.removed.isEmpty)
        draft.selectStorage(drive,account:"one",folder:"D/f",files:&files)
        #expect(files.removed == ["source","output"] && draft.value.strings("operations").isEmpty)
        #expect(!draft.value.flag("eligible") && draft.value.strings("resources") == ["D/f"])
        #expect(!draft.validStorage(drive,account:row,files:ComponentFileChoices()))
        draft.selectStorage(drive,account:"two",files:&files)
        #expect(draft.value.strings("resources").isEmpty)
        draft.selectStorage(drive,account:"",files:&files)
        #expect(draft.value["connection"] == nil)
        draft.selectStorage(.webdav,account:"web",files:&files)
        #expect(draft.value.strings("resources") == ["dav"])
    }

    @Test func localHandoffUsesExactFolderAndNeverAuthorizesOriginalEdits() throws {
        let root = FileManager.default.temporaryDirectory.appending(path:"storage-ui-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let upload = root.appending(path:"Report.txt")
        try Data("synthetic".utf8).write(to:upload)
        let area = UUID(), drive = Profile.onedrive
        let binding = BindingDraft(existing:.object(["area":.string(area.uuidString),"entry":.string("onedrive"),
            "installation":.string("I"),"connection":.string("one"),"resources":.array([.string("D/F")])]))
        let row = account(drive,drive.permissions)
        var files = ComponentFileChoices()
        files.pins["source"] = try ComponentFilePin.choose(upload,directory:false)
        files.pins["output"] = try ComponentFilePin.choose(root,directory:true)
        for action in ["delete","transfer","update","move"] {
            files.actions = ["read",action]
            #expect(!binding.validStorage(drive,account:row,files:files))
        }
        files.actions = ["list","read"]
        #expect(binding.validStorage(drive,account:row,files:files))
        let (payload,staged) = try files.stage(binding.value,in:root.appending(path:"handoff"))
        #expect(staged.count == 2 && !payload.prettyJSON.contains(root.path))
        for file in staged {
            let grant = try JSONDecoder().decode(ComponentFileGrant.self,from:Data(contentsOf:file))
            #expect(grant.resource == "D/F" && grant.area == area && grant.installation == "I")
            #expect(grant.actions == (grant.pin.name == nil ? ["create"] : ["list","read"]))
        }
    }
}

extension ComponentStorageBindingTests {
    @Test func googleDriveIsViewOnlyWithSeparateLocalAndRemoteScopes() {
        let drive = Profile.googledrive
        let choice = ComponentJSON.object(["id":.string("googledrive"),"origin":.string(drive.origin)])
        #expect(Profile.binding(entry:"googledrive",choices:[choice]) == drive)
        #expect(Profile.binding(entry:"googledriveagent",choices:[choice]) == nil)
        #expect(Profile.connector(entry:"googledrive",choices:[choice]) == nil)
        for resources in [[],["root"],["ROOT"],["file","folder"],["folder/child"],[" Report "],["%20"]] {
            #expect(!drive.acceptsResources(resources))
        }
        #expect(drive.acceptsResources(["A_B-c"]))
        let actions = ["browse","details","preview","download","export","upload","replace","list","read","delete"]
        let ops = actions.map { name -> ComponentJSON in
            let local = ["list","read","delete"].contains(name)
            let action = local ? name : ["browse","details","preview"].contains(name) ? "read" : "create"
            let exec = ComponentJSON.object(["adapter":.string("host"),"version":.number(1),"action":.string(action),
                "capability":.string(local ? "file" : "service")]).updating("profile",local ? nil : choice)
            return ComponentJSON.object(["id":.string(name),"execution":exec,"availability":.array([.string("view")])])
                .updating("connection",local ? nil : .string("googledrive"))
        }
        let all = account(drive,drive.permissions)
        let list = account(drive,["drive.list"])
        let read = account(drive,["drive.list","drive.read"])
        let write = account(drive,["drive.list","drive.write"])
        #expect(drive.permitted(ops,account:list) == ["browse","details"])
        #expect(drive.permitted(ops,account:read) == ["browse","details","preview","download","list"])
        #expect(drive.permitted(ops,account:write) == ["browse","details","upload","list","read"])
        #expect(drive.permitted(ops,account:all) == Set(actions).subtracting(["delete","replace"]))
        #expect(drive.permitted(ops,account:account(drive,["drive.list","drive.export"])).isEmpty)
        #expect(drive.permitted(ops,account:account(drive,["drive.list","drive.agent"])).isEmpty)
        #expect(drive.permitted(ops.map { $0.updating("availability",.array([.string("agent")])) },account:all).isEmpty)
        #expect(drive.fileRoles(write) == ["source"] && drive.fileRoles(read) == ["output"])
        #expect(!drive.allowsCloud(all))
    }
}
