#if DEBUG
import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesDesktop

/// Opt in with a local debug server and a verified Files ZIP. No installed
/// services, preferences, pairing records or Keychain entries are consulted.
@MainActor struct ComponentFileCopyLoopbackTests {
    typealias JSON = ComponentJSON
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_FILE_COPY_TEST_SERVER"] != nil))
    func twoPairedClientsUseOneHostAndOneLocalDestination() async throws {
        try await pairedHost(.files)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_PAGE_PICKER_PDF"] != nil))
    func pairedPDFSelectionWithoutFiles() async throws {
        try await pairedHost(.pdf)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_FILES_DEVICE_ZIP"] != nil))
    func pairedDeviceCopiesUseTheGrantedRoots() async throws {
        try await pairedHost(.device)
    }

    private enum Fixture: String {
        case device = "AIDES_FILES_DEVICE_ZIP"
        case files = "AIDES_FILES_ZIP"
        case pdf = "AIDES_PAGE_PICKER_PDF"
    }

    private func pairedHost(_ fixture: Fixture) async throws {
        let env = ProcessInfo.processInfo.environment
        let executable = URL(fileURLWithPath:try #require(env["AIDES_FILE_COPY_TEST_SERVER"]))
        let zip = try Data(contentsOf:URL(fileURLWithPath:try #require(env[fixture.rawValue])))
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let work = root.appending(path:"workspace"), source = root.appending(path:"host"), output = root.appending(path:"client")
        for dir in [source,output] { try LocalImport.makeDirectory(dir) }
        let bytes = Data((0..<900001).map { UInt8(truncatingIfNeeded:$0) })
        let original = source.appending(path:"zero-零.bin")
        try bytes.write(to:original)
        let port = try loopbackPort()
        func process(_ args:[String]) -> Process {
            let p = Process()
            p.executableURL = executable
            p.arguments = args
            p.currentDirectoryURL = root
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.environment = ["HOME":root.path,"TMPDIR":root.path,"PATH":"/usr/bin:/bin","AIDES_DATA_DIR":work.path,
                "AIDES_TEST_COMPONENT_ROOT":work.path,"AIDES_MODEL_CACHE_DIR":root.appending(path:"cache").path,
                "AIDES_HOST":"127.0.0.1","AIDES_PORT":String(port)]
            return p
        }
        func helper(_ args:[String]) throws -> String {
            let p = process(args), pipe = Pipe()
            p.standardOutput = pipe
            try p.run()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
            return String(decoding:pipe.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self).trimmed
        }
        let service = process(["serve"])
        try service.run()
        defer { if service.isRunning { service.terminate(); service.waitUntilExit() } }
        let bootstrap = ServerClient(endpoint:try ServerEndpoint("http://127.0.0.1:\(port)"))
        for _ in 0..<100 {
            let result:JSON? = try? await bootstrap.get(["health"])
            if result?.text("status") == "ok" { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        try #require(service.isRunning)
        func pair(_ name:String) async throws -> ServerClient {
            let credential: AccountCredential = try await bootstrap.post(["pair"],body:["name":name,"code":try helper(["invite"])])
            return ServerClient(endpoint:bootstrap.endpoint,credential:credential,requests:ConnectionRequests(revoked:{}))
        }
        let local = try await pair("Host"), remote = try await pair(fixture == .device ? "Host" : "Receiver")
        let host = try #require(local.credential?.deviceID), device = try #require(remote.credential?.deviceID)
        try #require(host != device)
        let area = UUID()
        let _:JSON = try await local.post(["areas"],body:["id":area.uuidString,"name":"Synthetic","icon":"book"])
        func client(_ server:ServerClient) -> ComponentClient {
            ComponentClient(area:area) { try await server.post(["components","manage"],body:$0) }
        }
        let admin = client(local), view = client(remote)
        await admin.refresh()
        let workspace = try #require(UUID(uuidString:admin.catalog?.text("workspaceID") ?? ""))
        var register = DeviceCall(.register,workspace:workspace)
        register.profile = DeviceProfile(host,alias:"Host",enabled:true)
        register.localProof = try helper(["desktop-proof",workspace.uuidString,host.uuidString])
        let response:DeviceReply = try await local.post(["device-files"],body:register)
        try #require(response.board.host == host)
        func edit(_ action:String,_ fields:[String:JSON]) async throws -> JSON {
            try await admin.change(action,fields,at:try #require(admin.revision))
        }
        let install = try await edit("install",["zip":.string(zip.base64EncodedString())])
        let installation = try #require(install["installation"])
        _ = try await edit("join",["area":.string(area.uuidString),"installation":installation,
            "generation":try #require(install["generation"]),"workspaceID":.string(workspace.uuidString)])
        let grants = work.appending(path:"Context")
        try LocalImport.makeDirectory(grants)
        if fixture == .pdf {
            try await exercisePDF(source:source,output:output,grants:grants,admin:admin,view:view,local:local,
                                  remote:remote,workspace:workspace,area:area,host:host,installation:installation)
            #expect(try Data(contentsOf:original) == bytes)
            return
        }
        let copies = root.appending(path:"copies")
        try LocalImport.makeDirectory(copies)
        func bind(_ actions:Set<String>) async throws -> JSON {
            let token = UUID()
            let grant = ComponentFileGrant(pin:try ComponentFilePin.choose(source,directory:true),actions:actions,resource:"source",
                installation:try #require(installation.stringValue),area:area,entry:"files",binding:nil)
            try JSONEncoder().encode(grant).write(to:grants.appending(path:token.uuidString+".file-grant"))
            var tokens: [String:JSON] = ["source":.string(token.uuidString)]
            var operations = ["files","receive","preview"]
            if actions.contains("transfer") {
                let outputToken = UUID()
                let writable = ComponentFileGrant(pin:try ComponentFilePin.choose(copies,directory:true),actions:["create"],
                    resource:"source",installation:try #require(installation.stringValue),area:area,entry:"files",binding:nil)
                try JSONEncoder().encode(writable).write(to:grants.appending(path:outputToken.uuidString+".file-grant"))
                tokens["output"] = .string(outputToken.uuidString)
                operations.append("copy")
            }
            _ = try await edit("bind",["binding":.object(["area":.string(area.uuidString),"installation":installation,
                "kind":.string("connector"),"entry":.string("files"),"resources":.array([.string("source")]),
                "operations":.array(operations.map(JSON.string)),
                "fileTokens":.object(tokens)])])
            let connector = try #require(admin.bindings.first { $0.text("kind") == "connector" })
            _ = try await edit("bind",["binding":.object(["area":.string(area.uuidString),"installation":installation,
                "kind":.string("view"),"entry":.string("organizer"),"connector":.string(connector.fieldID)])])
            await view.refresh(force:true)
            return try #require(view.bindings.first { $0.text("kind") == "view" })
        }
        func prepare(_ binding:JSON) async throws -> ComponentFileCopy {
            let load = try await view.pageRequest("page",binding:binding)
            let page = try ComponentPage(try #require(load["page"]),tables:view.installations.first?["locales"]?.objectValue ?? [:])
            let action = try #require(page.action("receive"))
            try #require(view.nativeFileAction(action,page:binding) == "read")
            try #require(view.copyOperation(action,page:binding))
            let digest = try #require(page.action("digest"))
            #expect(!view.copyOperation(digest,page:binding))
            func invoke(_ action:JSON,_ input:JSON,automatic:Bool) async throws -> JSON {
                let output = try await view.pageRequest("invoke",binding:binding,fields:[
                    "operation":.string(action.text("operation")),"source":.string(action.fieldID),"input":input,
                    "requestID":.string(UUID().uuidString),"readOnly":.bool(automatic)])
                return try #require(output["data"])
            }
            let files = try #require(page.sources.first)
            var fields = try #require(page.content["state"])
            let listed = try await invoke(files,ComponentPage.parameters(files,state:fields,row:.null),automatic:true)
            let selected = try #require(listed.items("items").first)
            fields = fields.updating("first",selected["handle"])
            let row = try ComponentFileCopy.selected(action,page:page,fields:fields,data:["files":listed]) {
                view.nativeFileAction($0,page:binding) == "list"
            }
            let output = try await invoke(action,ComponentPage.parameters(action,state:fields,row:.null),automatic:false)
            return try ComponentFileCopy(output,selected:row,epoch:view.epoch,host:host,device:device)
        }
        if fixture == .device {
            _ = try await bind(["list","read","transfer"])
            try await exerciseDeviceCopy(original:original,copies:copies,admin:admin,
                local:local,remote:remote,workspace:workspace,area:area,host:host,device:device,
                installation:installation,generation:try #require(install["generation"]))
            return
        }
        let restricted = try await bind(["list","read"])
        do { _ = try await prepare(restricted); Issue.record("No transfer grant") }
        catch ServerError.response(403,_) {}
        // The aggregate page uses this customer's existing View grant. A
        // filename search and preview must not grant a copy or a script read.
        #expect(view.filesPage(restricted) == .organizer)
        let scope = LocationScope(workspace:workspace,area:area,project:nil)
        let browser = FileLocationSession(scope:scope,client:view,device:device,connected:{true}) { request, waitingForApple in
            try await remote.post(["file-locations"],body:request,waitingForApple:waitingForApple)
        }
        let note = source.appending(path:"Résumé-报告.txt")
        try Data("Synthetic note".utf8).write(to:note,options:.withoutOverwriting)
        browser.reload()
        await browser.task?.value
        let rootRow = try #require(browser.locations.first)
        #expect(!rootRow.actions.contains(.read))
        browser.open(rootRow)
        await browser.task?.value
        browser.search = "resume"
        browser.browse()
        await browser.task?.value
        let report = try #require(browser.directory?.items.first)
        #expect(browser.directory?.items.count == 1 && report.name == note.lastPathComponent)
        #expect(!FileCopyPlan.supports(report))
        browser.select(report)
        browser.perform(.preview)
        await browser.task?.value
        guard case let .text(content) = browser.preview?.content else {
            Issue.record("Authorized preview missing")
            return
        }
        #expect(content == "Synthetic note")
        for binding in admin.bindings.sorted(by:{ $0.text("kind") > $1.text("kind") }) {
            _ = try await edit("remove",["binding":.string(binding.fieldID)])
        }
        await browser.revalidate()
        #expect(browser.locations.isEmpty && browser.directory == nil)
        #expect(browser.selected == nil && browser.preview == nil)
        try FileManager.default.removeItem(at:note)
        let binding = try await bind(["list","read","transfer"])
        // A second paired client reviews an explicit copy using the shipped
        // Files connector. Neither client supplies bytes or a trusted path.
        let sample = Data(repeating:0xff,count:FileCopyPlan.maximumBytes)
        try sample.write(to:original,options:.atomic)
        let locations: FileLocationReply = try await remote.post(["file-locations"],body:FileLocationRequest(workspace:workspace,area:area))
        let location = try #require(locations.locations.first)
        #expect(location.outputRoot == "copies")
        let listing: FileLocationReply = try await remote.post(["file-locations"],body:FileLocationRequest(
            workspace:workspace,area:area,reference:location.reference,action:.browse))
        let selected = try #require(listing.items.first)
        let plan = FileCopyPlan(source:location.reference,item:selected.id,target:location.reference,name:"copy.bin")
        let review: FileCopyReply = try await remote.post(["file-copy"],body:FileCopyRequest.prepare(plan))
        let pending = try #require(review.id)
        let inspect = FileCopyRequest.status(workspace:workspace,id:pending)
        let inspected: FileCopyReply = try await local.post(["file-copy"],body:inspect)
        let proof = try #require(inspected.review?.approval)
        let vote = FileCopyRequest.approve(workspace:workspace,id:pending,approval:proof)
        var receipt: FileCopyReply = try await local.post(["file-copy"],body:vote)
        for _ in 0..<100 where receipt.status.running {
            try await Task.sleep(for:.milliseconds(25))
            receipt = try await remote.post(["file-copy"],body:inspect)
        }
        #expect(receipt.status == .verified)
        #expect(try Data(contentsOf:copies.appending(path:plan.name)) == sample)
        #expect(try Data(contentsOf:original) == sample)
        try bytes.write(to:original,options:.atomic)
        let item = try await prepare(binding)
        let destination = try item.choose(output,protected:[work.path])
        #expect(!FileManager.default.fileExists(atPath:destination.url.path))
        await #expect(throws:ServerError.self) {
            try await local.streamComponentFile(item.metadata,limit:bytes.count,host:host,consume:{ _ in Issue.record() })
        }
        var offsets = [Int]()
        try await item.save(to:destination,server:remote,check:{ [work.path] }) { done,_ in offsets.append(done) }
        #expect(offsets == [262144,524288,786432,900001])
        #expect(try Data(contentsOf:destination.url) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.path) == [item.name])
        #expect(throws:(any Error).self) { try item.choose(output,protected:[]) }
        try FileManager.default.removeItem(at:destination.url)
        // A consumed continuation cannot be reused even if this filename is vacant again.
        await #expect(throws:(any Error).self) {
            try await item.save(to:destination,server:remote,check:{ [] },progress:{ _,_ in })
        }
        let next = try await prepare(binding)
        let nextDestination = try next.choose(output,protected:[])
        await #expect(throws:CancellationError.self) {
            try await next.save(to:nextDestination,server:remote,check:{ [] },progress:{ _,_ in throw CancellationError() })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
        // The zero-length case still performs authenticated range and final checks.
        try Data().write(to:original,options:.atomic)
        let empty = try await prepare(binding)
        let emptyChoice = try empty.choose(output,protected:[])
        try await empty.save(to:emptyChoice,server:remote,check:{ [] },progress:{ done,total in
            #expect(done == 0 && total == 0)
        })
        #expect(try Data(contentsOf:emptyChoice.url).isEmpty)
        try FileManager.default.removeItem(at:emptyChoice.url)
        try bytes.write(to:original,options:.atomic)
        let interrupted = try await prepare(binding)
        let choice = try interrupted.choose(output,protected:[])
        var transient = remote
        let requests = ConnectionRequests(revoked:{})
        transient.requests = requests
        await #expect(throws:CancellationError.self) {
            try await interrupted.save(to:choice,server:transient,check:{ [] }) { done,total in
                if done == total { requests.invalidate() }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
        let colliding = try await prepare(binding)
        let clash = try colliding.choose(output,protected:[])
        let concurrent = Data("created concurrently".utf8)
        await #expect(throws:ComponentFileCopy.Failure.conflict) {
            try await colliding.save(to:clash,server:remote,check:{ [] }) { done,total in
                if done == total { try concurrent.write(to:clash.url,options:.withoutOverwriting) }
            }
        }
        #expect(try Data(contentsOf:clash.url) == concurrent)
        try FileManager.default.removeItem(at:clash.url)
        let swapped = try await prepare(binding)
        let changed = try swapped.choose(output,protected:[])
        let previous = root.appending(path:"old-folder")
        await #expect(throws:(any Error).self) {
            try await swapped.save(to:changed,server:remote,check:{ [] }) { done,total in
                if done == total {
                    try FileManager.default.moveItem(at:output,to:previous)
                    try LocalImport.makeDirectory(output)
                }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath:previous.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
        let removed = try await prepare(binding)
        let to = try removed.choose(output,protected:[])
        do {
            try await removed.save(to:to,server:remote,check:{ [] }) { done,total in
                if done == total { _ = try await edit("remove",["binding":.string(binding.fieldID)]) }
            }
            Issue.record("Late save after page revocation")
        } catch ServerError.response(403,_) {}
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
        #expect(try Data(contentsOf:original) == bytes)
    }

    private func loopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET,SOCK_STREAM,0)
        try #require(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to:&address) { p in
            p.withMemoryRebound(to:sockaddr.self,capacity:1) { bind(fd,$0,length) == 0 && getsockname(fd,$0,&length) == 0 }
        }
        try #require(result)
        return UInt16(bigEndian:address.sin_port)
    }
}
#endif
