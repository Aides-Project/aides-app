import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct EcoImmichUITests {
    let area = UUID()
    let connection = UUID().uuidString
    let installation = UUID().uuidString
    let user = UUID().uuidString.lowercased()
    let album = UUID().uuidString.lowercased()
    let destination = UUID().uuidString.lowercased()
    var pair: String { user + "/" + album }
    var root: String { pair + "/" + destination }
    let names = ["browse","preview","metadata","create","add","remove","upload","download","list","read"]
    let scopes = ["albums.read","assets.view","metadata.model","albums.create","albums.add","albums.remove",
                  "assets.upload","assets.download"]

    func strings(_ ids: [String]) -> ComponentJSON { .array(ids.map(ComponentJSON.string)) }

    var account: ComponentJSON {
        .object(["id":.string(connection),"installation":.string(installation),"entry":.string("immich"),
            "declaration":.string("immich"),"method":.string("token"),"origin":.string("https://immich.invalid"),
            "scopes":strings(scopes),"serviceOperations":strings(Array(names.dropLast(2)))])
    }

    func operation(_ name: String) -> ComponentJSON {
        let local = name == "list" || name == "read"
        let action = local ? name : ["upload","create","download"].contains(name) ? "create" :
            ["add","remove"].contains(name) ? "update" : "read"
        let execution = ComponentJSON.object(["adapter":.string("host"),"version":.number(1),
            "capability":.string(local ? "file" : "service"),"action":.string(action)])
            .updating("profile",local ? nil : .object(["id":.string("immich")]))
        return ComponentJSON.object(["id":.string(name),"execution":execution,"resources":strings(["album"]),
            "availability":strings([name == "metadata" ? "agent" : "view"]),
            "effects":strings(local ? ["read"] : [action,"outbound"]),
            "output":.object(["properties":.object(["preview":.object(["type":.string("object")])])])])
            .updating("connection",local ? nil : .string("immich"))
    }

    var definition: ComponentJSON {
        .object(["connections":.array([.object(["id":.string("immich"),"origin":.string("https://immich.invalid")])]),
                 "resources":.array([.object(["id":.string("album"),"type":.string("directory")])]),
                 "operations":.array(names.map(operation))])
    }

    var binding: ComponentJSON {
        .object(["kind":.string("connector"),"id":.string("connector"),"area":.string(area.uuidString),
            "installation":.string(installation),"entry":.string("immich"),"version":.number(1),
            "enabled":.bool(true),"connection":.string(connection),"resources":strings([root]),"operations":strings(names),
            "fileSelections":.object(["source":.object(["resource":.string(root),"actions":strings(["read"])]),
                                      "output":.object(["resource":.string(root),"actions":strings(["create"])])])])
    }

    @Test func singleRootHasTwoOrThreeDistinctCanonicalUUIDs() throws {
        let service = try #require(ServiceResourceSelection(connector:definition,entry:"immich",installation:installation))
        #expect(service.resourceOperations == Set(names))
        #expect(service.valid(binding,account:account))
        #expect(service.validID(pair))
        #expect(!service.valid(binding.updating("resources",strings([pair,root])),account:account))
        for value in ["",user,root.uppercased(),root + "/",pair + "/" + album,user + "/" + user,
                      user + "/00000000-0000-0000-0000-000000000000","https://" + pair," " + pair,root + "/x"] {
            #expect(!service.validID(value))
        }
        let next = service.switching(binding,to:UUID().uuidString)
        #expect(next.strings("operations").isEmpty && next.strings("resources").isEmpty && !next.flag("eligible"))
        #expect(!ImmichSelection.available(binding.updating("resources",strings([pair])),allowed:Set(names)).contains("add"))
        #expect(L10n.lookup("Immich user and album IDs",language:.simplifiedChinese) == "Immich 用户和相册 ID")
    }

    @Test func separateScopeAndCatalogChecks() throws {
        let service = try #require(ServiceResourceSelection(connector:definition,entry:"immich",installation:installation))
        #expect(service.permitted(account) == Set(names))
        #expect(service.permitted(nil).isEmpty)
        for key in ["installation","method","origin","entry","id","declaration","serviceOperations","scopes"] {
            #expect(service.permitted(account.updating(key,nil)).isEmpty)
        }
        for (index,scope) in scopes.enumerated() {
            #expect(ImmichSelection.label(scope) != nil)
            #expect(!service.permitted(account.updating("scopes",strings(scopes.filter { $0 != scope }))).contains(names[index]))
        }
        #expect(ComponentAccountDraft(scopeText:"assets.download").missingServiceScopes("immich") == ["albums.read"])
        let download = account.updating("serviceOperations",strings(["browse","download"]))
        #expect(service.permitted(download) == ["browse","list","download"])
        #expect(ImmichSelection.fileRoles(binding,allowed:service.permitted(download)) == ["output"])
        #expect(ImmichSelection.fileRoles(binding,allowed:service.permitted(account)) == ["source","output"])
    }

    @Test func independentLocalAndPairedFilesAreBoundToTheAlbum() throws {
        var files = ComponentFileChoices()
        let all = Set(names)
        #expect(ImmichSelection.validFiles(binding,files:files,allowed:all))
        let changed = binding.updating("resources",strings([pair]))
        #expect(!ImmichSelection.validFiles(changed,files:files,allowed:all))
        let invalid = ComponentJSON.object(["resource":.string(root),"actions":strings(["create","delete"])])
        #expect(!ImmichSelection.validFiles(binding.updating("fileSelections",.object(["output":invalid])),files:files,allowed:all))
        ServiceUploadSelection.clearFiles(binding,files:&files)
        #expect(files.removed == ["source","output"])
        #expect(ImmichSelection.available(binding,allowed:all,files:files).isDisjoint(with:ImmichSelection.transfers))
        let host = UUID(), device = UUID()
        for role in ["source","output"] {
            let scope = ResourceScope(target:host,binding:binding,purpose:role,folder:role == "output",
                                      actions:role == "output" ? ["create"] : ["read"])
            let token = scope.fields.updating("requester",.string(device.uuidString)).updating("status",.string("ready"))
                .updating("id",.string(UUID().uuidString)).updating("name",.string("Images"))
            files.accept(try ReadyResource(token,scope:scope,requester:device))
        }
        #expect(ImmichSelection.validFiles(binding,files:files,allowed:all))
        let payload = try files.applyRemote(to:binding,host:host,device:device)
        #expect(payload["fileTokens"]?.objectValue?.count == 2)
        #expect(throws:ServerError.self) { try files.applyRemote(to:changed,host:host,device:device) }
        #expect(throws:ServerError.self) { try files.applyRemote(to:binding,host:host,device:UUID()) }
    }
}
