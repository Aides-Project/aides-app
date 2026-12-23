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
            let manifest = try read("component.json")
            let connector = try read("connector/" + name + ".json")
            let choices = ComponentAccountDraft.declarations(connector)
            #expect(ComponentStorageProfile.connector(entry:name,choices:choices) == profile)
            let account = ComponentJSON.object(["entry":.string(name),"declaration":.string(name),"method":.string(profile.method),
                "origin":.string(profile.origin),"scopes":.array(profile.permissions.map(ComponentJSON.string))])
            let ops = connector.items("operations")
            #expect(!ops.isEmpty && profile.permitted(ops,account:account) == Set(ops.map(\.fieldID)))
            let tables = ["en":try read("locales/en.json"),"zh-Hans":try read("locales/zh-Hans.json")]
            for entry in manifest.items("views") + manifest.items("widgets") {
                let path = entry.text("entry")
                try #require(path.wholeMatch(of: /(views|widgets)\/[a-z0-9_-]+\.json/) != nil)
                let page = try read(path)
                let en = try ComponentPage(page,tables:tables,preferences:["en"])
                let zh = try ComponentPage(page,tables:tables,preferences:["zh-Hans"])
                #expect(en.title != zh.title && !en.title.contains("@l10n:") && !zh.title.contains("@l10n:"))
                if path.hasPrefix("views/") {
                    let source = try #require(en.sources.first { $0.text("operation") == "browse" })
                    let key = profile == .onedrive ? "folder" : "path"
                    let args = try ComponentPage.parameters(source,state:page["state"] ?? .null,row:.null)
                    #expect(args[key] == .string(""))
                }
                tested += 1
            }
        }
        #expect(tested > 0)
    }
}
