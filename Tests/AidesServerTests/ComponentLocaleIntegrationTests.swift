import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentLocaleIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LOCALE_FIXTURES"] != nil))
    func verifiedArchivesAndLocalImports() async throws {
        let fixtures = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_LOCALE_FIXTURES"]))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory, testImports:true)
        let gateway = OperationGateway(registry:registry)
        let a = PairedDevice(name:"Desk"), b = PairedDevice(name:"Laptop")
        try await service.store.update { state in
            state.app.devices = [a,b]
            state.contextRevision = 1
        }
        func call(_ action:String, _ fields:[String:CJ] = [:], device:UUID? = nil) async throws -> CJ {
            var body = fields
            body["action"] = .string(action)
            body["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(body), device:device ?? a.id, service:service)
        }
        let capability = ["localeCapability":CJ.int(3)]
        func install(_ path:String, replacing:CJ? = nil) async throws -> CJ {
            let zip = try Data(contentsOf: fixtures.appending(path:path))
            var fields = ["zip":CJ.string(zip.base64EncodedString())]
            fields["installation"] = replacing
            return try await call("install",fields)
        }
        for name in ["calendar","finance","github","library","terminal"] {
            let path = "archives/\(name)-1.2.0.zip"
            let installed = try await install(path)
            let id = try #require(installed["installation"])
            let state = await service.store.snapshot()
            let record = try #require(state.installed?[id.text])
            try registry.verifyContents(record)
            let files = try LocalImport(at: registry.root.appending(path:record.directoryName)).files
            let (_, definitions) = try PackageContract(files:files).validate()
            #expect(definitions == record.definitions)
            let catalog = try await call("catalog",capability)
            let item = try #require(catalog["installations"]?.list.first { $0["id"] == id })
            #expect(item["languages"]?.strings == ["en","zh-Hans"])
            let peer = try await call("catalog",capability,device:b.id)
            #expect(peer["installations"] == catalog["installations"])
            let namesOnly = try await call("catalog",["localeCapability":.int(3),"languagesOnly":.bool(true)])
            #expect(namesOnly["installations"]?.list.first?["locales"] == nil)
            #expect(namesOnly["installations"]?.list.first?["languages"] == item["languages"])
            if name == "terminal" { #expect(item["locales"]?["en"]?["inspect.showPath"] == nil) }
            let stamp = try #require(item["localeStamp"])
            let cached = try await call("catalog",["localeCapability":.int(3),"knownLocales":.object([id.text:stamp])])
            #expect(cached["installations"]?.list.first?["locales"] == nil)
            let old = try await call("catalog")
            #expect(old["installations"]?.list.first?["locales"] == nil)
            for (kind,entry) in record.manifest.entries where kind == .view || kind == .widget {
                let page = try #require(definitions[entry.entry])
                #expect(!NativePresentation.accepts(page,capability:.int(2)))
                #expect(NativePresentation.accepts(page,capability:.int(3)))
                let key = String(page["title"]!.text.dropFirst(ComponentMessages.marker.count))
                for tag in ["en","zh-Hans"] { #expect(item["locales"]?[tag]?[key]?.stringValue != nil) }
            }
            var broken = files
            broken["locales/en.json"] = Data("{}".utf8)
            let token = UUID()
            try LocalImport(source:"fixture",files:broken).stage(in:host.directory,id:token)
            await #expect(throws:(any Error).self) { try await call("install",["token":.id(token),"installation":id]) }
            let afterFailure = await service.store.snapshot()
            #expect(afterFailure.installed?[id.text]?.generation == record.generation)
            if name == "calendar" {
                _ = try await install("extra/calendar-1.2.0.zip",replacing:id)
                let changed = try await call("catalog",capability)
                #expect(changed["installations"]?.list.first?["locales"]?["fr"]?["agenda.title"] == .string("Sept jours"))
                #expect(changed["installations"]?.list.first?["localeStamp"] != stamp)
                _ = try await install(path,replacing:id)
                let restored = try await call("catalog",capability)
                #expect(restored["installations"]?.list.first?["locales"]?["fr"] == nil)
            }
            _ = try await call("uninstall",["installation":id])
            let removed = try await call("catalog",capability)
            #expect(removed["installations"]?.list.isEmpty == true)
            print("Verified localized installation", name)
        }
        for version in ["1.0.0","1.1.0"] {
            let installed = try await install("legacy/calendar-\(version).zip")
            let id = try #require(installed["installation"])
            let catalog = try await call("catalog",capability)
            if version == "1.1.0" {
                #expect(catalog["installations"]?.list.first?["languages"]?.strings == ["en","zh-Hans"])
            }
            _ = try await call("uninstall",["installation":id])
        }
        await #expect(throws:(any Error).self) { try await call("catalog",capability,device:UUID()) }
    }
}
