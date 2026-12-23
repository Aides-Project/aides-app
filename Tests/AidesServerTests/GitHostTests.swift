#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct Repository {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    var folder: URL { root.appending(path: "repo") }

    init(_ format: String = "sha1") throws {
        try LocalImport.makeDirectory(folder)
        _ = try git("init","--object-format=" + format,"-b","main")
        _ = try git("config","user.name","Synthetic")
        _ = try git("config","user.email","test@example.invalid")
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
    func write(_ path: String, _ content: String) throws { try Data(content.utf8).write(to: folder.appending(path: path)) }

    @discardableResult func git(_ args: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: GitTool.programs[0])
        process.currentDirectoryURL = folder
        process.arguments = ["-c","core.hooksPath=/dev/null"] + args
        process.environment = ["GIT_CONFIG_NOSYSTEM":"1", "GIT_CONFIG_GLOBAL":"/dev/null", "HOME":root.path, "LC_ALL":"C"]
        let stream = Pipe()
        process.standardOutput = stream
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = stream.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ComponentAdapterError.failed }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    func snapshot() async throws -> GitSnapshot {
        try await GitSnapshot.capture(folder, identity: ComponentAdapterHost.directoryID(folder), check: {})
    }

    fileprivate func gateway() async throws -> GitGateway {
        let host = try Host(environment: ["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace: host.directory)
        try LocalImport.makeDirectory(registry.data)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let reads = ["summary","status","branches","history","diff"]
        let actions = ["stage","commit"]
        let operations = (reads + actions).map { action in
            let effects = actions.contains(action) ? #"["update","execute"]"# : #"["read"]"#
            return #"""
            {"id":"\#(action)","name":"\#(action)","effects":\#(effects),"availability":["view","agent"],"resources":["repository"],
            "input":{"type":"object","additionalProperties":true},"output":{"type":"object","additionalProperties":true},
            "execution":{"adapter":"host","capability":"command","profile":{"id":"git"},"action":"\#(action)","version":1}}
            """#
        }.joined(separator: ",")
        let connector = #"{"resources":[{"id":"repository","type":"directory"}],"operations":[\#(operations)]}"#
        let sources = reads.map { #"{"id":"\#($0)","operation":"\#($0)"}"# }.joined(separator: ",")
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources)],
         "actions":[{"id":"stage","operation":"stage"},{"id":"commit","operation":"commit"}],
         "layout":[{"type":"button","action":"stage"},{"type":"button","action":"commit"}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"views/panel.json":Data(view.utf8)])
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        let first = PairedDevice(name:"Host"), second = PairedDevice(name:"Client")
        let page = try await service.store.update { state in
            state.app.devices += [first,second]
            var board = DeviceBoard()
            board.host = first.id
            state.devices = board
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.keys.first)
            let token = UUID()
            try JSONEncoder().encode(["path":folder.path]).write(to: registry.data.appending(path:token.uuidString + ".directory"))
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"resources":.array([.string("repository")]),"directoryToken":.id(token),
                "operations":.array((reads + actions).map(CJ.string))]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(source.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        return GitGateway(service:service, page:page, device:second.id)
    }
}

private struct GitGateway {
    let service: AidesService
    let page: ComponentBinding
    let device: UUID
    func call(_ name: String, _ fields: [String:CJ] = [:], id: UUID = UUID(), allow: Bool = true,
              delivery: ComponentDelivery = .init()) async throws -> CJ {
        try await service.invokePage(.object(["action":.string(name == "approve" ? "approve" : "invoke"),
            "hostCapabilities":HostCapability.advertisement, "binding":.id(page.id),"version":.int(page.version),
            "area":.id(page.area),"operation":.string(name),"requestID":.id(id),"approval":.id(id),"allow":.bool(allow),
            "readOnly":.bool(!["stage","commit","approve"].contains(name)),"input":.object(fields)]),
            device:device, delivery:delivery)
    }
}

struct GitHostTests {
    @Test(arguments: ["sha1","sha256"])
    func readsThroughPairedGateway(_ format: String) async throws {
        let repo = try Repository(format)
        defer { repo.remove() }
        let gateway = try await repo.gateway()
        let empty = try await gateway.call("status")
        #expect(empty["data"]?["head"] == .string(""))
        #expect(empty["data"]?["clean"] == .bool(true))
        let name = "-hello * [foo] 中文\nline.txt"
        try repo.write(name, "first")
        try repo.git("add","--",name)
        try repo.git("commit","-m","one")
        let first = try repo.git("rev-parse","HEAD")
        try repo.write(name, "second")
        try repo.git("add","--",name)
        try repo.git("commit","-m","two")
        let second = try repo.git("rev-parse","HEAD")
        try repo.write(name,"third")
        try repo.write(".env","never disclose")
        let summary = try await gateway.call("summary")
        #expect(summary["data"] == .object(["count":.int(2),"branch":.string("main"),"repository":.string("repository")]))
        let status = try await gateway.call("status")
        #expect(status["data"]?["items"]?.list.contains(where: { $0["path"] == .string("[sensitive]") }) == true)
        #expect(status["data"]?["head"] == .string(second))
        let path: [String:CJ] = ["path":.string(name)]
        let range: [String:CJ] = ["path":.string(name),"from":.string(first),"to":.string(second)]
        let history = try await gateway.call("history",range)
        #expect(history["data"]?["items"]?.list.first?["subject"] == .string("two"))
        #expect(try await gateway.call("branches")["data"]?["items"]?.list.first?["commit"] == .string(second))
        #expect(try await gateway.call("diff",path)["data"]?["text"]?.text.contains("+third") == true)
        #expect(try await gateway.call("diff",range)["data"]?["text"]?.text.contains("+second") == true)
        #expect(try await gateway.call("diff",["path":.string(".env")])["data"]?["kind"] == .string("sensitive"))
        try repo.git("checkout","--detach",first,"-f")
        #expect(try await gateway.call("status")["data"]?["reason"] == .string("detached"))
    }

    @Test(arguments: [Duration.zero, .milliseconds(-1)])
    func rejectsExpiredBudgetBeforeResolvingExecutable(_ timeout: Duration) {
        #expect(throws: ComponentAdapterError.limit) {
            try ComponentProcess(program: "", timeout: timeout)
        }
    }

    @Test func rejectsUntrustedPathsAndConfiguration() async throws {
        let repo = try Repository()
        defer { repo.remove() }
        for path in ["../a","x/../a",".git/config","x/.GIT/objects","/outside","x//y","x\0y"] {
            #expect(throws: ComponentAdapterError.invalid) { try GitQuery(action:"diff",input:.object(["path":.string(path)])) }
        }
        #expect(throws: ComponentAdapterError.invalid) { try GitQuery(action:"history",input:.object(["to":.string("--help")])) }
        #expect(throws: ComponentAdapterError.invalid) { try GitQuery(action:"push",input:.object([:])) }
        #expect(throws: ComponentAdapterError.invalid) { try GitQuery(action:"status",input:.object(["command":.string("anything")])) }
        let marker = repo.root.appending(path:"executed")
        let script = "#!/bin/sh\ntouch " + marker.path + "\n"
        try repo.write(".git/hooks/pre-commit",script)
        let hook = repo.folder.appending(path:".git/hooks/pre-commit")
        try FileManager.default.setAttributes([.posixPermissions:0o700], ofItemAtPath:hook.path)
        try repo.git("config","core.fsmonitor",hook.path)
        try repo.git("config","credential.helper","!touch " + marker.path)
        try repo.git("config","filter.test.clean","touch " + marker.path)
        try repo.write(".gitattributes","* filter=test\n")
        try repo.write("file","abc")
        let copy = try await repo.snapshot()
        defer { copy.remove() }
        #expect(copy.policy.restricted)
        let read = try await GitRead(snapshot:copy,alias:"test",check:{})
        #expect(read.reason == "policy")
        #expect(!FileManager.default.fileExists(atPath:copy.root.appending(path:".git/hooks/pre-commit").path))
        // Defense in depth: even a direct test-only invocation of Git
        // cannot read a synthetic sibling, fork a shell or start a helper.
        let outside = repo.root.appending(path:"other")
        try Data("not granted".utf8).write(to:outside)
        await #expect(throws: ComponentAdapterError.failed) { try await read.tool.run(["hash-object","--",outside.path]) }
        await #expect(throws: ComponentAdapterError.failed) {
            try await read.tool.run(["-c","alias.probe=!echo should-never-run","probe"])
        }
        await #expect(throws: ComponentAdapterError.failed) {
            try await read.tool.run(["ls-remote","file://" + repo.folder.path])
        }
        #expect(!FileManager.default.fileExists(atPath:marker.path))
        await #expect(throws: ComponentAdapterError.limit) { try await read.tool.run(["status"],limit:1) }
        await #expect(throws: ComponentAdapterError.limit) { try await read.tool.run(["status"],timeout:.zero) }
        await #expect(throws: ComponentAdapterError.limit) { try await read.tool.run(["status"],timeout:.milliseconds(-1)) }
        await #expect(throws: ComponentAdapterError.limit) { try await read.tool.run(["status"],timeout:.nanoseconds(1)) }
        await #expect(throws: ComponentAdapterError.denied) {
            try await GitRead(snapshot:copy,alias:"test",check:{ throw ComponentAdapterError.denied })
        }
        try repo.write(".gitmodules","")
        await #expect(throws: ComponentAdapterError.denied) { try await repo.snapshot() }
        try FileManager.default.removeItem(at:repo.folder.appending(path:".gitmodules"))
        try FileManager.default.createSymbolicLink(at:repo.folder.appending(path:"link"),withDestinationURL:repo.root)
        await #expect(throws: ComponentAdapterError.denied) { try await repo.snapshot() }
        try FileManager.default.removeItem(at:repo.folder.appending(path:"link"))
        try FileManager.default.moveItem(at:repo.folder.appending(path:".git"),to:repo.root.appending(path:"external"))
        try repo.write(".git","gitdir: ../external")
        await #expect(throws: ComponentAdapterError.denied) { try await repo.snapshot() }
    }

    @Test(arguments: ["sha1","sha256"])
    func writesOnlyWhatWasReviewed(_ format: String) async throws {
        let repo = try Repository(format)
        defer { repo.remove() }
        let client = try await repo.gateway()
        try repo.write("seed","original")
        try repo.git("add","seed")
        try repo.git("commit","-m","base")
        let base = try repo.git("rev-parse","HEAD")
        let name = "-*.txt"
        try repo.write(name,"initial content")
        try repo.write("other.txt","unselected")
        let stage: [String:CJ] = ["paths":.array([.string(name)])]
        let commit: [String:CJ] = ["paths":.array([.string(name)]),"message":.string("selected only")]
        let declined = UUID(), stale = UUID(), accepted = UUID(), submit = UUID()
        _ = try await client.call("stage",stage,id:declined)
        #expect(try await client.call("approve",id:declined,allow:false)["status"] == .string("denied"))
        _ = try await client.call("stage",stage,id:stale)
        try repo.write(name,"after review")
        await #expect(throws: ComponentAdapterError.conflict) { try await client.call("approve",id:stale) }
        #expect(try repo.git("diff","--cached","--name-only").isEmpty)
        let review = try await client.call("stage",stage,id:accepted)
        #expect(review["status"] == .string("waiting"))
        #expect(review["review"]?["arguments"]?.text.contains("Synthetic <test@example.invalid>") == true)
        #expect(review["review"]?["arguments"]?.text.contains(base) == true)
        #expect(try await client.call("approve",id:accepted)["data"]?["status"] == .string("staged"))
        #expect(try repo.git("diff","--cached","--name-only") == name)
        #expect(try await client.call("diff",["path":.string(name),"staged":.bool(true)])["data"]?["text"]?.text.contains("+after review") == true)
        let staleCommit = UUID()
        _ = try await client.call("commit",commit,id:staleCommit)
        try repo.git("config","user.name","Synthetic B")
        await #expect(throws: ComponentAdapterError.conflict) { try await client.call("approve",id:staleCommit) }
        #expect(try repo.git("rev-parse","HEAD") == base)
        let proposal = try await client.call("commit",commit,id:submit)
        #expect(proposal["review"]?["arguments"]?.text.contains("selected only") == true)
        #expect(proposal["review"]?["arguments"]?.text.contains("Synthetic B") == true)
        let completed = try await client.call("approve",id:submit)
        #expect(completed["data"]?["status"] == .string("committed"))
        #expect(completed["data"]?["head"] == .string(try repo.git("rev-parse","HEAD")))
        #expect(try repo.git("rev-parse","HEAD^") == base)
        #expect(try repo.git("show","-s","--format=%s") == "selected only")
        #expect(try repo.git("show","-s","--format=%an") == "Synthetic B")
        #expect(try repo.git("diff-tree","-r","--no-commit-id","--name-only","HEAD") == name)
        #expect(try repo.git("status","--porcelain") == "?? other.txt")
        #expect(try await client.call("commit",commit,id:submit)["status"] == .string("ok"))
        #expect(try repo.git("rev-list","--count","HEAD") == "2")
        try repo.git("fsck","--strict")
    }

    @Test func preservesExistingIndexAndRejectsConflictAndRevocation() async throws {
        let repo = try Repository()
        defer { repo.remove() }
        let client = try await repo.gateway()
        try repo.write("saved","untouched")
        try repo.write("fresh","new")
        try repo.git("add","saved")
        let prior = try repo.git("rev-parse",":saved")
        let stage: [String:CJ] = ["path":.string("fresh")]
        let submission: [String:CJ] = ["path":.string("fresh"),"message":.string("not all")]
        let id = UUID()
        _ = try await client.call("stage",stage,id:id)
        _ = try await client.call("approve",id:id)
        await #expect(throws: ComponentAdapterError.conflict) { try await client.call("commit",submission) }
        #expect(try repo.git("rev-parse",":saved") == prior)
        #expect(try repo.git("diff","--cached","--name-only") == "fresh\nsaved")
        try repo.git("commit","-m","base")
        try repo.git("mv","saved","renamed")
        let rename = try await client.call("status")
        let rows = try #require(rename["data"]?["items"]?.list)
        #expect(rows.contains { $0["previous"] == .string("saved") })
        #expect(rows.contains { $0["path"] == .string("saved") })
        try repo.git("commit","-m","move")
        try repo.git("checkout","-b","side")
        try repo.write("fresh","side")
        try repo.git("add","fresh")
        try repo.git("commit","-m","side")
        try repo.git("checkout","main")
        try repo.write("fresh","main")
        try repo.git("add","fresh")
        try repo.git("commit","-m","main")
        #expect(throws: ComponentAdapterError.failed) { try repo.git("merge","side") }
        #expect(try await client.call("status")["data"]?["reason"] == .string("conflict"))
        await #expect(throws: ComponentAdapterError.denied) { try await client.call("stage",stage) }
        try repo.git("merge","--abort")
        try repo.write("fresh","proposed")
        let revoked = UUID()
        _ = try await client.call("stage",stage,id:revoked)
        try await client.service.store.update { state in
            let connector = try state.pageConnector(client.page)
            state.components.directories[connector.id] = nil
            state.components.settings[connector.id] = nil
        }
        await #expect(throws: (any Error).self) { try await client.call("approve",id:revoked) }
        #expect(try repo.git("diff","--cached","--name-only").isEmpty)
    }

    @Test func projectionsAndPolicyBoundaries() async throws {
        let repo = try Repository()
        defer { repo.remove() }
        let client = try await repo.gateway()
        try repo.write(".env","synthetic")
        try repo.write("[sensitive]","real file with reserved label")
        try repo.write("binary.dat","a\0b")
        try repo.write("large.txt",String(repeating:"line\n",count:230_000))
        try repo.write("text.txt","sample")
        let copy = try await repo.snapshot()
        defer { copy.remove() }
        #expect(try Data(contentsOf:copy.root.appending(path:".env")).isEmpty)
        for (name,kind) in [(".env","sensitive"),("[sensitive]","sensitive"),("binary.dat","binary"),("large.txt","large")] {
            let result = try await client.call("diff",["path":.string(name)])
            #expect(result["data"]?["kind"] == .string(kind))
            #expect(result["data"]?["text"] == .string(""))
        }
        for path in [".env","[sensitive]","keys/id_ed25519","local/credentials.json"] {
            await #expect(throws: ComponentAdapterError.denied) { try await client.call("stage",["path":.string(path)]) }
        }
        let text = try await client.call("diff",["path":.string("text.txt")])
        #expect(text["data"]?["text"]?.text.contains("+sample") == true)
        try repo.git("add","text.txt")
        try repo.git("commit","-m","one")
        let first = try repo.git("rev-parse","HEAD")
        let firstDiff = try await client.call("diff",["path":.string("text.txt"),"to":.string(first)])
        #expect(firstDiff["data"]?["text"]?.text.contains("+sample") == true)
        try repo.git("config","commit.gpgSign","true")
        try repo.write("text.txt","new version")
        #expect(try await client.call("status")["data"]?["reason"] == .string("policy"))
        await #expect(throws: ComponentAdapterError.denied) { try await client.call("stage",["path":.string("text.txt")]) }
        try repo.git("config","--unset","commit.gpgSign")
        try repo.write(".git/objects/info/alternates","/outside")
        await #expect(throws: ComponentAdapterError.denied) { try await repo.snapshot() }
    }

    @Test func refusesIndexChangesAndOutstandingLocks() async throws {
        let repo = try Repository("sha256")
        defer { repo.remove() }
        let client = try await repo.gateway()
        try repo.write("new","a")
        try repo.write("other","b")
        let id = UUID()
        let stage: [String:CJ] = ["path":.string("new")]
        _ = try await client.call("stage",stage,id:id)
        try repo.git("add","other")
        await #expect(throws: ComponentAdapterError.conflict) { try await client.call("approve",id:id) }
        #expect(try repo.git("diff","--cached","--name-only") == "other")
        let blocked = UUID()
        _ = try await client.call("stage",stage,id:blocked)
        try repo.write(".git/index.lock","owned by another client")
        await #expect(throws: ComponentAdapterError.conflict) { try await client.call("approve",id:blocked) }
        #expect(try Data(contentsOf:repo.folder.appending(path:".git/index.lock")) == Data("owned by another client".utf8))
        try FileManager.default.removeItem(at:repo.folder.appending(path:".git/index.lock"))
        let first = UUID(), second = UUID()
        _ = try await client.call("stage",stage,id:first)
        _ = try await client.call("stage",stage,id:second)
        _ = try await client.call("approve",id:first)
        await #expect(throws: ComponentAdapterError.conflict) { try await client.call("approve",id:second) }
        #expect(try repo.git("diff","--cached","--name-only") == "new\nother")
        let commitID = UUID()
        let args: [String:CJ] = ["paths":.array([.string("new"),.string("other")]),"message":.string("root commit")]
        _ = try await client.call("commit",args,id:commitID)
        _ = try await client.call("approve",id:commitID)
        #expect(try repo.git("rev-list","--count","HEAD") == "1")
    }

    @Test func scopeAndAgentBoundary() async throws {
        let repo = try Repository()
        defer { repo.remove() }
        let client = try await repo.gateway()
        func origin(local: Bool, target: Bool = true) -> ComponentDelivery {
            ComponentDelivery(testHostHandler: { request in
                let variant = HostRequest(input:request.input, operation:request.operation, execution:request.execution,
                    settings:request.settings, action:request.action, capability:request.capability, caller:"agent",
                    profile:request.profile, binding:request.binding, device:request.device, id:request.id,
                    target:target ? request.target : nil, directory:request.directory, host:request.host,
                    store:request.store, selector:request.selector, localModel:local, conditional:nil,
                    check:request.check, credential:request.credential)
                return try await CommandHost.execute(variant)
            })
        }
        #expect(try await client.call("status",delivery:origin(local:true))["data"]?["clean"] == .bool(true))
        await #expect(throws: ComponentAdapterError.denied) {
            try await client.call("status",delivery:origin(local:false))
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await client.call("status",delivery:origin(local:true,target:false))
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await client.call("status",["resource":.string("other")])
        }
        try FileManager.default.moveItem(at:repo.folder,to:repo.root.appending(path:"prior"))
        try LocalImport.makeDirectory(repo.folder)
        try repo.git("init","-b","main")
        await #expect(throws: ComponentAdapterError.conflict) { try await client.call("summary") }
    }
}
#endif
