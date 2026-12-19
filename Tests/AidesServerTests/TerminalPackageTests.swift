import Foundation
import AidesCore
import Testing
@testable import AidesServer

/// Consume the final archive from a separate checkout. Ordinary app builds and
/// tests require neither the component repository nor any network access.
struct TerminalPackageTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TERMINAL_ZIP"] != nil))
    func localArchiveAndExplicitApproval() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TERMINAL_ZIP"])
        let root = URL(fileURLWithPath:"/private/tmp/aides-package-" + UUID().uuidString)
        let folder = root.appending(path:"input")
        try FileManager.default.createDirectory(at:folder, withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let files = ["Draft.txt","Notes.md",".hidden"]
        for name in files { try Data("private fixture".utf8).write(to:folder.appending(path:name)) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        let paired = PairedDevice(name:"Local")
        let other = PairedDevice(name:"Other")
        let area = Area(name:"Test",icon:.book,sortOrder:0)
        let source = try ComponentArchive.unpack(Data(contentsOf:URL(fileURLWithPath:path)))
        let page = try await service.store.update { state in
            state.app.devices += [paired,other]
            state.app.areas.append(area)
            try registry.install(source,state:&state)
            let installation = try #require(state.installed?.keys.first)
            let token = UUID()
            try JSONEncoder().encode(["path":folder.path]).write(to:registry.data.appending(path:token.uuidString+".directory"))
            try state.saveBinding(.object([
                "installation":.string(installation),"area":.id(area.id),"directoryToken":.id(token),
                "kind":.string("connector"),"entry":.string("folder"),"operations":.array([.string("location"),.string("entries")])
            ]),registry:registry)
            let connector = try #require(state.bindings?.first)
            try state.saveBinding(.object([
                "installation":.string(installation),"area":.id(area.id),"connector":.id(connector.id),
                "kind":.string("view"),"entry":.string("inspect")
            ]),registry:registry)
            return try #require(state.bindings?.first(where:{ $0.kind == .view }))
        }
        let snapshot = await service.store.snapshot()
        let presentation = snapshot.installed?[page.component]?.definition(page)?["presentationVersion"] ?? .int(2)
        func action(_ operation: String) async throws -> UUID {
            let id = UUID()
            let result = try await service.invokePage(.object([
                "presentationVersion":presentation,"action":.string("invoke"),"area":.id(area.id),"binding":.id(page.id),
                "requestID":.id(id),"version":.int(page.version),"operation":.string(operation),
                "readOnly":.bool(false),"input":.object([:])
            ]),device:paired.id)
            #expect(result["status"] == .string("waiting"))
            #expect(result["approval"] == .id(id))
            let summary = try #require(result["summary"]?.stringValue)
            let review = try #require(result["review"])
            #expect(review["operation"] == .string(operation))
            #expect(review["arguments"] == .string("{}"))
            let waiting = try await service.store.snapshot().projectedActivity(area: area.id, device: paired.id)
            #expect(waiting["items"]?.list.first { $0["id"] == .id(id) }?["review"] == review)
            #expect(summary.contains(operation == "location" ? "/bin/pwd -P" : "/bin/ls -1"))
            let displayed = try #require(summary.split(separator:"\n").first { $0.hasSuffix("/input") })
            let directory = URL(fileURLWithPath:String(displayed))
            #expect(try ComponentAdapterHost.directoryID(directory) == ComponentAdapterHost.directoryID(folder))
            return id
        }
        func approve(_ id:UUID, _ allow:Bool, _ device:UUID) async throws -> CJ {
            try await service.invokePage(.object([
                "presentationVersion":presentation,"action":.string("approve"),"area":.id(area.id),"binding":.id(page.id),
                "approval":.id(id),"version":.int(page.version),"allow":.bool(allow)
            ]),device:device)
        }
        if presentation == .int(3) {
            let gateway = OperationGateway(registry:registry)
            let old: [String:CJ] = ["presentationVersion":.int(2),"action":.string("page"),
                "area":.id(area.id),"binding":.id(page.id),"version":.int(page.version)]
            await #expect(throws:(any Error).self) {
                try await gateway.manage(.object(old),device:paired.id,service:service)
            }
            let localCatalog = try await gateway.manage(.object(["action":.string("catalog"),"localeCapability":.int(3),
                "area":.id(area.id)]),device:paired.id,service:service)
            let tables = try #require(localCatalog["installations"]?.list.first?["locales"]?.objectValue)
            #expect(tables["zh-Hans"]?["inspect.showPath"] == .string("显示文件夹路径"))
            let loaded = try await gateway.manage(.object(old.merging(["presentationVersion":presentation]) { _,new in new }),
                                                   device:paired.id,service:service)
            #expect(loaded["page"]?["title"] == .string("@l10n:inspect.title"))
            #expect(loaded["locales"] == nil)
            try ComponentMessages(tables).validate(pages:[try #require(loaded["page"])])
        }
        let refused = try await action("entries")
        if presentation == .int(3) {
            await #expect(throws:(any Error).self) {
                try await service.invokePage(.object(["presentationVersion":.int(2),"action":.string("approve"),
                    "area":.id(area.id),"binding":.id(page.id),"version":.int(page.version),
                    "approval":.id(refused),"allow":.bool(true)]),device:paired.id)
            }
        }
        #expect(try await approve(refused,false,paired.id)["status"] == .string("denied"))
        let pwd = try await action("location")
        await #expect(throws:(any Error).self) { try await approve(pwd,true,other.id) }
        let result = try await approve(pwd,true,paired.id)
        #expect(result["data"]?["exitCode"]?.intValue == 0)
        #expect(result["data"]?["output"]?.stringValue?.trimmingCharacters(in:.newlines) == folder.path)
        await #expect(throws:(any Error).self) { try await approve(pwd,true,paired.id) }
        let entries = try await action("entries")
        let listing = try await approve(entries,true,paired.id)
        #expect(listing["data"]?["output"]?.stringValue == "Draft.txt\nNotes.md\n")
        let pending = try await action("location")
        let moved = root.appending(path:"original")
        try FileManager.default.moveItem(at:folder,to:moved)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        await #expect(throws:(any Error).self) { try await approve(pending,true,paired.id) }
        _ = try await service.store.update { state in
            try OperationGateway(registry:registry).apply(.init(state.contextRevision ?? 0,.uninstall(page.component,[area.id])),
                                                           device:paired.id,state:&state)
        }
        await #expect(throws:(any Error).self) { try await action("location") }
        #expect(await service.store.snapshot().installed?.isEmpty == true)
        for name in files { #expect(try Data(contentsOf:moved.appending(path:name)) == Data("private fixture".utf8)) }
    }
}
