#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Install all five independent service packages in one disposable workspace.
/// Two independent TLS peers check the credentials on every request. The
/// caller explicitly copies only the selected counters between operations.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SERVICE_SUITE"] != nil))
struct ServiceSuiteIntegrationTests {
    private func peer(_ name: String, under root: URL) throws -> (Process, ServiceTransport) {
        let folder = root.appending(path:name)
        try FileManager.default.createDirectory(at:folder, withIntermediateDirectories:false)
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/\(name).py")
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath:"/usr/bin/python3")
        process.arguments = ["-I",script.path]
        process.currentDirectoryURL = folder
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            let line = String(decoding:output.fileHandleForReading.availableData,as:UTF8.self)
            let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
            let anchor = try Data(contentsOf:folder.appending(path:"ca.der"))
            return (process,ServiceTransport(loopbackTestAnchor:anchor,port:port))
        } catch {
            stopLoopbackServer(process)
            throw error
        }
    }

    @Test func selectedCountersToReviewedPage() async throws {
        let folder = URL(filePath:try #require(ProcessInfo.processInfo.environment["AIDES_SERVICE_SUITE"]))
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let (cloud, sourceTransport) = try peer("cloudflare",under:root)
        defer { stopLoopbackServer(cloud) }
        let (notes, targetTransport) = try peer("notion",under:root)
        defer { stopLoopbackServer(notes) }
        let delivery = ComponentDelivery(testHostHandler:{ request in
            switch request.profile {
            case "cloudflare": return try await ServiceHost.execute(request,transport:sourceTransport)
            case "notion": return try await ServiceHost.execute(request,transport:targetTransport)
            default: throw ComponentAdapterError.denied
            }
        })
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let first = Area(name:"Work",icon:.book,sortOrder:0), second = Area(name:"Other",icon:.book,sortOrder:1)
        let registry = ComponentRegistry(workspace:host.directory)
        try await service.store.update { state in
            state.app.devices += [owner,remote]
            var profile = DeviceProfile(owner.id,alias:"Host",enabled:false)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
            state.app.areas += [first,second]
            state.contextRevision = state.contextRevision ?? 0
        }
        let names = ["cloudflare","email","notion","onedrive","webdav"]
        for name in names {
            let bytes = try Data(contentsOf:folder.appending(path:name+".zip"))
            try await service.installFixtureArchive(ComponentArchive.unpack(bytes), as: owner.id)
        }
        let packages = try await service.store.update { state -> [String:UUID] in
            var packages = [String:UUID]()
            for name in names {
                let package = try #require(state.installed?.values.first { $0.manifest.id == name })
                try registry.verifyContents(package)
                packages[name] = package.installation
            }
            let all = packages.values.map(\.uuidString)
            state.components.areaMembers = [first.id:all,second.id:all]
            return packages
        }
        #expect(Set(packages.values).count == 5)
        let gateway = OperationGateway(registry:registry)
        func manage(_ action:String,_ fields:[String:CJ]) async throws -> CJ {
            let policy:[String:CJ] = ["action":.string(action),"hostCapabilities":HostCapability.advertisement,
                                     "revision":.int(await service.store.snapshot().contextRevision ?? 0)]
            return try await gateway.manage(.object(fields.merging(policy) { $1 }),device:owner.id,service:service)
        }
        func grant(_ entry:String, origin:String, subject:String, secret:String, scopes:[String], resource:String,
                   operations:[String], view:String) async throws -> (UUID,ComponentBinding) {
            let installation = try #require(packages[entry])
            let linked = try await manage("connect",["installation":.id(installation),"entry":.string(entry),
                "declaration":.string(entry),"origin":.string(origin),"name":.string("Work"),"method":.string("token"),
                "subject":.string(subject),"secret":.string(secret),"scopes":.array(scopes.map(CJ.string))])
            let id = try linked.identifier("connection")
            return try await service.store.update { state in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(first.id),"kind":.string("connector"),
                    "entry":.string(entry),"resources":.array([.string(resource)]),"connection":.id(id),
                    "operations":.array(operations.map(CJ.string))]),registry:registry)
                let connector = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(first.id),"kind":.string("view"),
                    "entry":.string(view),"connector":.id(connector.id)]),registry:registry)
                return (id,try #require(state.bindings?.last))
            }
        }
        let tenant = String(repeating:"a",count:32)
        let zone = tenant + "/" + String(repeating:"b",count:32)
        let (reader, source) = try await grant("cloudflare",origin:CloudflareService.origin,subject:tenant,
            secret:"fixture",scopes:["zone.read","analytics.read"],resource:zone,operations:["traffic"],view:"traffic")
        let account = "11111111-1111-4111-8111-000000000000"
        let page = account + "/page/11111111-1111-4111-8111-000000000001"
        let (writer, target) = try await grant("notion",origin:NotionService.origin,subject:account,
            secret:"synthetic",scopes:["content.read","content.insert"],resource:page,
            operations:["page","blocks","append"],view:"pages")
        func call(_ binding:ComponentBinding,_ op:String,_ input:[String:CJ] = [:], key:UUID = UUID(),
                  area:UUID? = nil, allow:Bool = true, on server:AidesService? = nil) async throws -> CJ {
            try await (server ?? service).invokePage(.object(["action":.string(op == "approve" ? "approve":"invoke"),
                "binding":.id(binding.id),"area":.id(area ?? binding.area),"version":.int(binding.version),
                "operation":.string(op),"approval":.id(key),"allow":.bool(allow),"requestID":.id(key),
                "input":.object(input),"hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4),
                "readOnly":.bool(["traffic","page","blocks"].contains(op))]),device:remote.id,delivery:delivery)
        }
        let week:[String:CJ] = ["resource":.string(zone),"days":.int(7)]
        let selected:[String:CJ] = ["resource":.string(page)]
        let sourceLog = root.appending(path:"cloudflare/calls"), targetLog = root.appending(path:"notion/calls")
        await #expect(throws:(any Error).self) { try await call(source,"traffic",week,area:second.id) }
        await #expect(throws:(any Error).self) { try await call(target,"page",selected,area:second.id) }
        #expect(!FileManager.default.fileExists(atPath:sourceLog.path))
        #expect(!FileManager.default.fileExists(atPath:targetLog.path))
        let report = try #require(try await call(source,"traffic",week)["data"])
        let requests = try #require(report["requests"]?.intValue), errors = try #require(report["errors"]?.intValue)
        #expect(requests == 700 && errors == 14)
        let text = "Cloudflare 7d · \(requests) requests · \(errors) errors"
        let version = try #require(try await call(target,"page",selected)["data"]?["version"])
        let change:[String:CJ] = ["resource":.string(page),"version":version,"type":.string("paragraph"),"text":.string(text)]
        let sourceTrace = try Data(contentsOf:sourceLog), targetTrace = try Data(contentsOf:targetLog)
        let rejected = UUID()
        let proposal = try await call(target,"append",change,key:rejected)
        #expect(proposal["status"] == .string("waiting"))
        let arguments = try #require(proposal["review"]?["arguments"]?.stringValue)
        #expect(try JSONDecoder().decode(CJ.self,from:Data(arguments.utf8)) == .object(change))
        #expect(try await call(target,"approve",key:rejected,allow:false)["status"] == .string("denied"))
        #expect(try Data(contentsOf:targetLog) == targetTrace)
        let accepted = UUID()
        #expect(try await call(target,"append",change,key:accepted)["status"] == .string("waiting"))
        try Data("lost".utf8).write(to:root.appending(path:"notion/case"))
        await #expect(throws:ComponentAdapterError.unknown) { try await call(target,"approve",key:accepted) }
        _ = try await manage("disconnect",["connection":.id(reader)])
        try Data().write(to:root.appending(path:"notion/case"))
        let reopened = try await AidesService(host:host)
        let current = await reopened.store.snapshot()
        #expect(current.components.connections[reader] == nil && current.components.connections[writer] != nil)
        await #expect(throws:(any Error).self) { try await call(source,"traffic",week,on:reopened) }
        #expect(try Data(contentsOf:sourceLog) == sourceTrace)
        #expect(try await call(target,"append",change,key:accepted,on:reopened)["status"] == .string("unknown"))
        let rows = try #require(try await call(target,"blocks",selected,on:reopened)["data"]?["items"]?.list)
        #expect(rows.filter { $0["value"] == .string(text) }.count == 1)
        let trace = try String(contentsOf:targetLog,encoding:.utf8).split(separator:"\n")
        #expect(trace.filter { $0.hasPrefix("PATCH ") }.count == 1)
    }
}
#endif
