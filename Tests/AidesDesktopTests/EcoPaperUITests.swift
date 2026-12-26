import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct EcoPaperUITests {
    let area = UUID()
    let connection = UUID().uuidString
    let installation = UUID().uuidString
    let tag = ComponentJSON.string("73")
    let names = ["count","search","versions","preview","compare","update","upload","task","read","list"]

    func strings(_ values: [String]) -> ComponentJSON { .array(values.map(ComponentJSON.string)) }

    var account: ComponentJSON {
        .object(["id":.string(connection), "installation":.string(installation), "entry":.string("paperless"),
                 "origin":.string("https://paperless.invalid"), "name":.string("Archive"), "method":.string("token"),
                 "declaration":.string("paperless"), "serviceOperations":strings(Array(names.dropLast(2))),
                 "scopes":strings(["documents.read","documents.preview","documents.edit","documents.upload"])])
    }

    var definition: ComponentJSON {
        let operations = names.map { name -> ComponentJSON in
            let file = ["list","read"].contains(name)
            let action = file ? name : name == "upload" ? "create" : name == "update" ? "update" : "read"
            let execution = ComponentJSON.object(["adapter":.string("host"),"version":.number(1),
                "capability":.string(file ? "file" : "service"), "action":.string(action)])
                .updating("profile",file ? nil : .object(["id":.string("paperless")]))
            let callers = name == "count" ? ["widget","view"] : name == "search" ? ["view","agent"] : ["view"]
            return ComponentJSON.object(["id":.string(name),"execution":execution,"availability":strings(callers),
                "effects":strings(file ? ["read"] : [action,"outbound"]),"resources":strings(["tag"]),
                "output":.object(["properties":.object(["preview":.object(["type":.string("object")])])])])
                .updating("connection",file ? nil : .string("paperless"))
        }
        return .object(["connections":.array([.object(["id":.string("paperless"),"origin":.string("https://paperless.invalid")])]),
                        "resources":.array([.object(["type":.string("directory"),"id":.string("tag")])]),
                        "operations":.array(operations)])
    }

    var binding: ComponentJSON {
        .object(["kind":.string("connector"),"id":.string("connector"),"area":.string(area.uuidString),
                 "installation":.string(installation),"version":.number(1),"entry":.string("paperless"),
                 "connection":.string(connection),"operations":strings(names),"resources":.array([tag]),
                 "fileSelections":.object(["source":.object(["resource":tag,"actions":strings(["read"])])]),
                 "enabled":.bool(true)])
    }

    @Test func oneTagAndApprovedTokenOnly() throws {
        let service = try #require(ServiceResourceSelection(connector:definition,entry:"paperless",installation:installation))
        #expect(service.resourceOperations == Set(names))
        #expect(service.permitted(account) == Set(names))
        #expect(service.valid(binding,account:account))
        #expect(service.validID("2147483647"))
        #expect(!service.valid(binding.updating("resources",strings(["2","3"])),account:account))
        for bad in ["", " 1", "01", "0", "+1", "-1", "2.0", "١", "2147483648", "tags/1"] {
            #expect(!service.validID(bad))
        }
        for key in ["installation","method","origin","id","entry","declaration","serviceOperations","scopes"] {
            #expect(service.permitted(account.updating(key,nil)).isEmpty)
        }
        #expect(service.permitted(account.updating("serviceOperations",strings(["count"]))) == ["count"])
        #expect(service.permitted(account.updating("scopes",strings(["documents.read"]))) == ["search","versions","count"])
        #expect(service.switching(binding,to:UUID().uuidString).strings("operations").isEmpty)
    }

    @Test func uploadRequiresSeparateSourceGrant() {
        var files = ComponentFileChoices()
        #expect(ServiceUploadSelection.validFiles(binding,files:files,allowed:Set(names)))
        #expect(!ServiceUploadSelection.validFiles(binding,files:files,allowed:["count"]))
        #expect(!ServiceUploadSelection.hasSource(binding.updating("resources",strings(["74"]))))
        for actions in [["list"],["read","transfer"],["read","create"],["read","delete"]] {
            let source = ComponentJSON.object(["resource":tag,"actions":strings(actions)])
            #expect(!ServiceUploadSelection.hasSource(binding.updating("fileSelections",.object(["source":source]))))
        }
        ServiceUploadSelection.clearFiles(binding,files:&files)
        #expect(files.removed == ["source"])
        #expect(!ServiceUploadSelection.chosen(binding,files:files))
        #expect(ServiceUploadSelection.validFiles(binding,files:files,allowed:["count"]))
    }
}

extension EcoPaperUITests {
    @Test func wordpressMediaAndCanvaExportStaySeparate() throws {
        for entry in ["wordpress","canva"] {
            let json = definition.prettyJSON.replacingOccurrences(of:"paperless",with:entry)
                .replacingOccurrences(of:"\"tag\"",with:"\"service\"")
            let connector = try JSONDecoder().decode(ComponentJSON.self,from:Data(json.utf8))
            let service = try #require(ServiceResourceSelection(connector:connector,entry:entry,installation:installation))
            #expect(service.resourceOperations.contains("list"))
            #expect(service.uploadSource == (entry == "wordpress"))
            guard entry == "wordpress" else { continue }
            #expect(service.validID("123456789012345"))
            #expect(!service.validID("1234567890123456"))
            #expect(!service.validID("000123"))
            let user = account.updating("entry",.string(entry)).updating("declaration",.string(entry))
                .updating("origin",.string("https://wordpress.invalid")).updating("method",.string("appPassword"))
                .updating("scopes",strings(["posts.read","media.upload"]))
                .updating("serviceOperations",strings(["upload"]))
            #expect(service.permitted(user) == ["list","read","upload"])
            #expect(service.permitted(user.updating("scopes",strings(["posts.read"]))).isEmpty)
        }
    }
}
