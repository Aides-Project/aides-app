import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct PageLocationEntryTests {
    typealias J = ComponentJSON

    struct Catalog {
        let f = PageLocationPickerTests.Fixture()
        let installation = UUID().uuidString
        let source: J
        let view: J
        let connector: J
        let package: J
        let listing: J = .object(["items":.array([.object(["kind":.string("external")])])])

        @MainActor init(operation: J, source: J, resource: String = "source", entry: String = "reader") {
            self.source = source
            let row = J.object(["installation":.string(installation),"area":.string(f.area.uuidString),
                                "enabled":.bool(true),"version":.number(1)])
            view = row.updating("id",.string(f.page.uuidString)).updating("kind",.string("view"))
                .updating("entry",.string("edit")).updating("connector",.string(f.binding.uuidString))
                .updating("connectorVersion",.number(1))
            let grant = J.object(["resource":.string(resource),"actions":.array([.string("list"),.string("read")])])
            connector = row.updating("id",.string(f.binding.uuidString)).updating("kind",.string("connector"))
                .updating("entry",.string(entry)).updating("resources",.array([.string(resource)]))
                .updating("operations",.array([.string(operation.fieldID)]))
                .updating("fileSelections",.object(["source":grant]))
            let definition = J.object(["operations":.array([operation])])
            package = .object(["id":.string(installation),"connectors":.object([entry:definition])])
        }

        @MainActor func grant(replace: J? = nil, old: Bool = false, list: J? = nil) async -> PageLocationGrant? {
            let payload = J.object(["fileLocationPicker":.number(old ? 0 : 1),"workspaceID":.string(f.workspace.uuidString),
                "revision":.number(1),"installations":.array([package]),"bindings":.array([view,replace ?? connector])])
            let client = ComponentClient(area:f.area) { _ in payload }
            await client.refresh()
            return client.locationGrant(source,view:view,listing:list ?? listing,workspace:f.workspace,host:f.host)
        }
    }

    @Test func restrictToActiveHumanExternalFileSources() async throws {
        let source = J.object(["id":.string("files"),"operation":.string("files")])
        let execution = J.object(["capability":.string("file"),"action":.string("list"),
                                  "adapter":.string("host"),"version":.number(1)])
        let op = J.object(["id":.string("files"),"execution":execution,"availability":.array([.string("view")]),
                           "effects":.array([.string("read")])])
        let c = Catalog(operation:op,source:source)
        #expect(await c.grant() != nil)
        #expect(await c.grant(old:true) == nil)
        #expect(await c.grant(replace:c.connector.updating("version",.number(2))) == nil)
        #expect(await c.grant(replace:c.connector.updating("enabled",.bool(false))) == nil)
        #expect(await c.grant(replace:c.connector.updating("operations",.array([]))) == nil)
        #expect(await c.grant(replace:c.connector.updating("fileSelections",nil)) == nil)
        #expect(await c.grant(list:.object(["items":.array([.object(["kind":.string("managed")])])])) == nil)
        for update in [execution.updating("adapter",.string("script")),execution.updating("capability",.string("apple")),
                       execution.updating("profile",.object(["id":.string("logs.list")]))] {
            let bad = Catalog(operation:op.updating("execution",update),source:source)
            #expect(await bad.grant() == nil)
        }
    }

    /// Use real, unpacked components and a synthetic catalog without comp-files.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_LOCATION_PICKER_PACKAGES"] != nil))
    func packageControls() async throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_LOCATION_PICKER_PACKAGES"]))
        for name in ["documents","presentations","spreadsheets","pdf","data-tools","email","webdav","onedrive","google-drive","library"] {
            func load(_ path: String) throws -> J {
                let url = root.appending(path:name).appending(path:path)
                return try JSONDecoder().decode(J.self,from:Data(contentsOf:url))
            }
            let manifest = try load("component.json")
            var count = 0
            for view in manifest.items("views") {
                let definition = try load(view.text("entry"))
                let tables = ["en":try load("locales/en.json"),"zh-Hans":try load("locales/zh-Hans.json")]
                let page = try ComponentPage(definition,tables:tables,preferences:["zh-Hans"])
                func controls(_ nodes: [J]) -> [J] { nodes + nodes.flatMap { controls($0.items("children")) } }
                for node in controls(page.controls) {
                    guard let field = PageLocationContext.field(node,page:page),
                          let source = page.sources.first(where:{ $0.fieldID == node.text("source") }) else { continue }
                    for item in manifest.items("connectors") where view.strings("requires").contains("connector:" + item.fieldID) {
                        let connector = try load(item.text("entry"))
                        guard let op = connector.items("operations").first(where:{ $0.fieldID == source.text("operation") }),
                              op["execution"]?["capability"] == .string("file") else { continue }
                        let resource = source["input"]?["resource"]?.stringValue ?? "source"
                        let c = Catalog(operation:op,source:source,resource:resource,entry:item.fieldID)
                        _ = try #require(await c.grant())
                        #expect(field.isEmpty == ["email","onedrive","google-drive"].contains(name))
                        let action = field.isEmpty ? node.items("children").compactMap { page.action($0.text("action")) }.first :
                            (page.sources + page.content.items("actions")).first { $0["input"]?["handle"] == .string("$state." + field) }
                        if let action {
                            let handle = J.string(c.f.handle)
                            let output = try ComponentPage.parameters(action,state:(definition["state"] ?? .object([:])).updating(field,handle),
                                                                      row:.object(["handle":handle]))
                            #expect(output["handle"] == handle)
                        }
                        count += 1
                    }
                }
            }
            if name == "library" { #expect(count == 0) }
            else if name == "email" { #expect(count == 7) }
            else { #expect(count >= 1, "Missing native picker for \(name)") }
        }
    }
}
