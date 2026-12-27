import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Run against clean, verified ZIP extractions when these optional packages
/// are available. No network, workspace or credential is needed.
@MainActor struct ComponentStoragePackageTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_STORAGE_PACKAGES"] != nil))
    func hostDeclarationsAndLocalizedPages() throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_STORAGE_PACKAGES"]))
        var tested = 0
        for profile in ComponentStorageProfile.allCases {
            let name = profile.rawValue
            let directory = root.appending(path:name)
            guard FileManager.default.fileExists(atPath:directory.path) else { continue }
            func read(_ relative: String) throws -> ComponentJSON {
                let url = directory.appending(path:relative)
                return try JSONDecoder().decode(ComponentJSON.self,from:Data(contentsOf:url))
            }
            let unpacked = try UnpackedComponentFixture(at: directory)
            let manifest = unpacked.manifest
            let connector = try unpacked.connector(name)
            let choices = ComponentAccountDraft.declarations(connector)
            #expect(ComponentStorageProfile.binding(entry:name,choices:choices) == profile)
            var account = ComponentJSON.object(["entry":.string(name),"declaration":.string(name),"method":.string(profile.method),
                "origin":.string(profile.origin),"scopes":.array(profile.permissions.map(ComponentJSON.string))])
            let ops = connector.items("operations")
            if profile == .dropbox {
                let signed = ops.filter { $0["connection"] == .string("dropbox") }.map { ComponentJSON.string($0.fieldID) }
                account = account.updating("serviceOperations",.array(signed))
            }
            #expect(!ops.isEmpty && profile.permitted(ops,account:account) == Set(ops.map(\.fieldID)))
            let tables = ["en":try read("locales/en.json"),"zh-Hans":try read("locales/zh-Hans.json")]
            for entry in manifest.items("views") + manifest.items("widgets") {
                let path = entry.text("entry")
                try #require(path.wholeMatch(of: /(views|widgets)\/[a-z0-9_-]+\.json/) != nil)
                let page = try path.hasPrefix("widgets/") ? unpacked.liveWidget(entry.fieldID) : read(path)
                let en = try ComponentPage(page,tables:tables,preferences:["en"])
                let zh = try ComponentPage(page,tables:tables,preferences:["zh-Hans"])
                #expect(en.title != zh.title && !en.title.contains("@l10n:") && !zh.title.contains("@l10n:"))
                if path.hasPrefix("views/") {
                    let source = try #require(en.sources.first { $0.text("operation") == "browse" })
                    let key = profile != .webdav ? "folder" : "path"
                    let args = try ComponentPage.parameters(source,state:page["state"] ?? .null,row:.null)
                    #expect(args[key] == .string(""))
                }
                tested += 1
            }
        }
        #expect(tested > 0)
    }
}

extension ComponentStoragePackageTests {
    @Test func noLocalGrantDoesNotRequestAnOptionalHostFileList() async throws {
        let op = ComponentJSON.object(["id":.string("list"),"availability":.array([.string("view")]),
            "execution":.object(["adapter":.string("host"),"capability":.string("file"),
                "version":.number(1),"action":.string("list")])])
        let connector = ComponentJSON.object(["operations":.array([op.updating("effects",.array([.string("read")]))
            .updating("resources",.array([.string("folder")]))])])
        let page = try ComponentPage(.object(["title":.string("Files"),
            "dataSources":.array([.object(["id":.string("cloud"),"operation":.string("browse")]),
                                   .object(["id":.string("host"),"operation":.string("list")])]),
            "layout":.array([.object(["type":.string("text"),"text":.string("Select")])])]))
        for profile in ComponentStorageProfile.allCases {
            let root = profile == .dropbox ? "dbid:demo/42/id:folder" : profile == .onedrive ? "D/F" : "dav"
            var account = ComponentJSON.object(["declaration":.string(profile.rawValue),"entry":.string(profile.rawValue),
                "origin":.string(profile.origin),"method":.string(profile.method),
                "scopes":.array(profile.permissions.map(ComponentJSON.string))])
            if profile == .dropbox {
                account = account.updating("serviceOperations",.array([.string("browse"),.string("download")]))
            }
            let binding = ComponentJSON.object(["operations":.array([.string("list"),.string("browse")]),
                "resources":.array([.string(root)])])
            let grant = ComponentJSON.object(["actions":.array([.string("create")]),"resource":.string(root)])
            func allowed(_ value: ComponentJSON) -> Set<String> {
                ComponentStorageContext(profile:profile,account:account,binding:value).allowedSources(page,connector:connector)
            }
            var invoked = [String]()
            let result = try await PageReadBatch.load(page,fields:.object([:]),only:allowed(binding),
                invoke:{ source in
                    invoked.append(source.fieldID)
                    return .object(["status":.string("ok"),"data":.object(["items":.array([])])])
                },accept:{ _ in true },purge:{ _ in Issue.record("A remote-only binding must not touch local files") })
            #expect(invoked == ["cloud"] && result.failures.isEmpty && result.data["host"] == nil)
            let selected = binding.updating("fileSelections",.object(["output":grant]))
            #expect(allowed(selected) == ["cloud","host"])
            #expect(allowed(selected.updating("operations",.array([.string("browse")]))) == ["cloud"])
            #expect(allowed(selected.updating("resources",.array([.string("OTHER")]))) == ["cloud"])
        }
    }
}
