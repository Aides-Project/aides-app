#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct MailAttachmentTests {
    static let path = ProcessInfo.processInfo.environment["AIDES_TEST_ATTACHMENTS_ARCHIVE"]

    static let previewSchema = #"""
    "properties":{"preview":{"type":"object","additionalProperties":true},"name":{"type":"string"},
        "kind":{"type":"string"},"mediaType":{"type":"string"},"size":{"type":"integer"}},
    """#

    @Test func routesAreHumanOnly() {
        let routes = MailAttachmentService.routes + GmailAttachmentService.routes
        #expect(routes.count == 15)
        #expect(Set(routes.map(\.profile)) == ["fastmail","outlook","gmail","icloud","imap"])
        for route in routes {
            #expect(route.callers == ["view"] && route.scopes == ["mail.attachment"])
            #expect(route.action == (route.requiresResource ? "create" : "read"))
            #expect(!route.inputs.contains("name") && !route.inputs.contains("path"))
            #expect(throws:ComponentAdapterError.denied) {
                try ContentUse.projection(.object(["status":.string("ok")]),operation:route.operation)
            }
        }
        if GmailOAuth.installed == nil {
            let registered = ServiceHost.adapters.flatMap { $0.routes }
            #expect(!registered.contains { $0.profile == "gmail" })
        }
    }

    static func output(_ options: inout [String:CJ], registry:ComponentRegistry, root:URL) throws {
        let folder = root.appending(path:"downloads")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        let grant = try ComponentFileGrant(pin:ComponentFilePin.choose(folder,directory:true),actions:["create"],
            resource:"attachments",installation:CJ.object(options).field("installation"),area:CJ.object(options).identifier("area"),
            entry:CJ.object(options).field("entry"),binding:nil)
        let token = UUID()
        try JSONEncoder().encode(grant).write(to:registry.data.appending(path:token.uuidString + ".file-grant"))
        options["resources"] = .array([.string("attachments")])
        options["fileTokens"] = .object(["output":.id(token)])
        options["operations"] = .array((options["operations"]?.list ?? []) + [.string("filelist")])
    }

    static func exercise(_ service:AidesService, page:ComponentBinding, device:UUID, delivery:ComponentDelivery,
                         root:URL, row:CJ, name:String, value:String,
                         swap:() throws -> Void, restore:() throws -> Void) async throws {
        func call(_ op:String,_ input:[String:CJ] = [:],key:UUID = UUID(),allow:Bool = true,
                  automatic:Bool = false) async throws -> CJ {
            try await service.invokePage(.object(["action":.string(op == "approve" ? "approve":"invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(page.area),"operation":.string(op),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(automatic),
                "input":.object(input)]),device:device,delivery:delivery)
        }
        func run(_ op:String,_ input:[String:CJ]) async throws -> CJ {
            let key = UUID()
            let response = try await call(op,input,key:key)
            #expect(response["status"] == .string("waiting"))
            return try #require(try await call("approve",key:key)["data"])
        }
        let selected = ["id":try #require(row["id"]),"version":try #require(row["version"])]
        await #expect(throws:(any Error).self) { try await call("attachments",selected,automatic:true) }
        let items = try await run("attachments",selected)
        let part = try #require(items["items"]?.list.first)
        let digest = ComponentAdapterHost.digest(Data(value.utf8))
        #expect(part["name"] == .string(name) && part["size"] == .int(value.utf8.count))
        #expect(part["digest"] == .string(digest))
        let preview = selected.merging(["attachment":try #require(part["attachment"])]) { a,_ in a }
        let projected = try await run("attachmentpreview",preview)
        #expect(projected["preview"]?["text"] == .string(value))
        #expect(projected["handle"] == nil && projected["transfer"] == nil && projected["file"] == nil)
        try swap()
        await #expect(throws:ComponentAdapterError.conflict) { try await run("attachmentpreview",preview) }
        try restore()
        await MailAttachmentTicket.$testTime.withValue(Date.now.addingTimeInterval(601)) {
            await #expect(throws:ComponentAdapterError.denied) { try await call("attachmentpreview",preview) }
        }
        for key in ["id","version","attachment"] {
            var bad = preview
            bad[key] = .string("wrong")
            await #expect(throws:(any Error).self) { try await call("attachmentpreview",bad) }
        }
        let listed = try await call("filelist",["resource":.string("attachments")],automatic:true)
        let save = preview.merging(["resource":.string("attachments"),
                                    "directory":try #require(listed["data"]?["directory"])]) { a,_ in a }
        var fake = save
        fake["directory"] = .string(Host.token())
        await #expect(throws:ComponentAdapterError.denied) { try await call("attachmentsave",fake) }
        let output = root.appending(path:"downloads").appending(path:name)
        let reject = UUID()
        let review = try await call("attachmentsave",save,key:reject)
        let summary = try review.field("summary")
        #expect(summary.contains(name) && summary.contains("downloads") && summary.contains(digest))
        #expect(try await call("approve",key:reject,allow:false)["status"] == .string("denied"))
        #expect(!FileManager.default.fileExists(atPath:output.path))
        let stale = UUID()
        _ = try await call("attachmentsave",save,key:stale)
        await MailAttachmentTicket.$testTime.withValue(Date.now.addingTimeInterval(601)) {
            await #expect(throws:ComponentAdapterError.denied) { try await call("approve",key:stale) }
        }
        #expect(!FileManager.default.fileExists(atPath:output.path))
        let blocked = UUID()
        _ = try await call("attachmentsave",save,key:blocked)
        try swap()
        await #expect(throws:(any Error).self) { try await call("approve",key:blocked) }
        try restore()
        #expect(!FileManager.default.fileExists(atPath:output.path))
        let result = try await run("attachmentsave",save)
        let item = try #require(result["items"]?.list.first)
        #expect(item["status"] == .string("ok") && item["digest"] == .string(digest))
        let id = try result.identifier("receipt")
        let receipt = await service.store.snapshot().components.receipts[id]
        #expect(receipt?["fileJournal"]?["items"] == result["items"])
        #expect(try Data(contentsOf:output) == Data(value.utf8))
        await #expect(throws:(any Error).self) { try await call("attachmentsave",save) }
        #expect(try Data(contentsOf:output) == Data(value.utf8))
        try FileManager.default.removeItem(at:output)
        let pending = UUID()
        _ = try await call("attachmentsave",save,key:pending)
        try await service.store.update { state in
            let source = try state.pageConnector(page)
            var settings = try #require(state.components.settings[source.id]?.objectValue)
            settings["id"] = .id(source.id)
            settings["version"] = .int(source.version)
            settings["entry"] = .string(source.entry)
            settings["kind"] = .string("connector")
            settings["installation"] = .string(source.component)
            settings["area"] = .id(source.area)
            settings["revokeFiles"] = .array([.string("output")])
            try state.saveBinding(.object(settings),registry:ComponentRegistry(workspace:root.appending(path:"workspace")))
            let current = try state.activeBinding(source.id)
            #expect(current.version != source.version)
            #expect(state.components.settings[source.id]?["fileGrants"] == nil)
        }
        await #expect(throws:(any Error).self) { try await call("approve",key:pending) }
        await #expect(throws:(any Error).self) { try await call("attachmentpreview",preview) }
        #expect(!FileManager.default.fileExists(atPath:output.path))
    }
}
#endif
