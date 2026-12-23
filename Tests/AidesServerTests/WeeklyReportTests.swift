#if DEBUG
import Foundation
import Testing
import AidesCore
@testable import AidesExecution
@testable import AidesServer

/// Load clean, unmodified distributable archives. The model and all provider
/// responses are synthetic. Never fall through to a production transport.
private let archives = ProcessInfo.processInfo.environment["AIDES_WEEKLY_ARCHIVES"].map { URL(filePath:$0) }
private final class WeeklyBundle {}
private let executables = Bundle(for: WeeklyBundle.self).bundleURL.deletingLastPathComponent()

private struct WeeklyPeer {
    let server: Process
    let root: URL
    let transport: ServiceTransport

    init(_ name: String, in temporary: URL) throws {
        root = temporary.appending(path:name)
        try LocalImport.makeDirectory(root)
        try Data("workspace".utf8).write(to:root.appending(path:"scenario"))
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/" + name + ".py")
        let pipe = Pipe()
        server = Process()
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        do {
            let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
            let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
            let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
            transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        } catch {
            stopLoopbackServer(server)
            throw error
        }
    }
}

private actor WeeklyRepository {
    private(set) var reads = 0
    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        try #require(url.host == "api.github.com" && url.path == "/repos/demo/sample/pulls")
        try #require(request.httpMethod == "GET")
        try #require(request.value(forHTTPHeaderField:"Authorization") == "Bearer fixture-repo")
        reads += 1
        func pull(_ number: Int, _ age: Double) -> CJ {
            .object(["number":.int(number),"state":.string("open"),"title":.string("Release \(number)"),
                     "head":.object(["sha":.string(String(repeating:"a",count:40))]),
                     "updated_at":.string(Date().addingTimeInterval(-age).ISO8601Format())])
        }
        let rows = [pull(81,3600),pull(82,8*86_400)]
        let response = try #require(HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",
            headerFields:["Content-Type":"application/json"]))
        return (try JSONEncoder().encode(rows),response)
    }
}

private struct WeeklyWorkspace {
    let f: OperationFixture
    let library: ReviewTestLibrary
    let model: ModelProfile
    let registry: ComponentRegistry
    let area: UUID
    var service: AidesService { f.service }
    var latest: @Sendable () async -> ServerState { { await service.store.snapshot() } }

    init(_ fixture: OperationFixture) async throws {
        f = fixture
        let store = fixture.service.store
        library = try await ReviewTestLibrary(root:fixture.root,store:store)
        model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
        registry = ComponentRegistry(workspace:fixture.service.host.directory,testImports:true)
        area = try #require(fixture.chat.areaID)
        try await store.update { state in
            var profile = DeviceProfile(fixture.owner,alias:"Host",enabled:true)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = fixture.owner
            state.devices?.profiles = [profile]
            state.contextRevision = state.contextRevision ?? 0
        }
    }

    func install(_ name: String) async throws -> UUID {
        let file = try #require(archives).appending(path:name + ".zip")
        let package = try ComponentArchive.unpack(Data(contentsOf:file))
        return try await service.store.update { state in
            try registry.install(package,state:&state)
            let item = try #require(state.installed?.values.first { $0.manifest.id == name })
            try registry.verifyContents(item)
            var members = state.components.areaMembers ?? [:]
            members[area,default:[]].append(item.storageKey)
            state.components.areaMembers = members
            return try #require(item.installation)
        }
    }

    func bind(_ id: UUID, _ entry: String, _ operations: [String], _ resource: String,
              connection: UUID? = nil, files: [String:CJ] = [:]) async throws -> ComponentBinding {
        try await service.store.update { state in
            var fields: [String:CJ] = ["installation":.id(id),"area":.id(area),"kind":.string("connector"),
                "entry":.string(entry),"resources":.array([.string(resource)]),
                "operations":.array(operations.map(CJ.string))]
            if let connection { fields["connection"] = .id(connection) }
            if !files.isEmpty { fields["fileTokens"] = .object(files) }
            try state.saveBinding(.object(fields),registry:registry)
            return try #require(state.bindings?.last)
        }
    }

    func source(_ name: String, operations: [String], resource: String) async throws -> ComponentBinding {
        let id = try await install(name)
        let entry = name == "github" ? "repository" : name
        let connection = UUID()
        try await service.store.update { state in
            if name == "github" {
                try service.host.saveAPIKey("fixture-repo",for:connection)
                state.components.connections[connection] = .object(["id":.id(connection),"name":.string("Repo"),
                    "installation":.id(id),"entry":.string(entry),"origin":.string("https://api.github.com")])
                return
            }
            let cf = name == "cloudflare"
            let scopes = cf ? ["zone.read","analytics.read"] : ["project.read","deployments.read"]
            let account = try HostAccount.decode(.object([
                "id":.id(connection),"installation":.id(id),"workspace":.id(try #require(state.workspaceID)),
                "owner":.id(f.owner),"generation":.id(UUID()),"name":.string(name),"entry":.string(entry),
                "origin":.string(cf ? CloudflareService.origin : VercelService.origin),
                "declaration":.string(name),"method":.string("token"),"privateNetwork":.bool(false),
                "subject":.string(String(resource.prefix(while:{ $0 != "/" }))),
                "permissions":.array(scopes.map(CJ.string))]))
            try account.validateOwner(in:state)
            try HostAccountVault(host:service.host).stage(HostAccountSecret(access:"fixture"),for:account)
            state.components.connections[connection] = try .encoding(account)
        }
        return try await bind(id,entry,operations,resource,connection:connection)
    }

    func start(_ question: String, selecting bindings: [ComponentBinding]) async throws -> ClaimedReply {
        let chat = Chat(title:"Weekly report",role:.area,areaID:area)
        try await service.store.update { $0.app.chats.append(chat) }
        var selected = TurnSelection(revision:await latest().contextRevision ?? 0)
        selected.lookup = true
        selected.approved = bindings.map(\.id)
        selected.modelID = model.id
        let message = NewMessage(text:question,modelID:model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,selection:selected)
        _ = try await service.message(in:chat.id,input:message,deviceID:f.owner)
        return try #require(try await service.store.claimQueuedReply())
    }

    func session(_ claim: ClaimedReply, delivery: ComponentDelivery, resume: Bool = false) async throws -> TurnSession {
        let state = await latest()
        let request = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
        var turn = try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:registry,base:base,
            recovering:resume,componentStore:service.store,componentHost:service.host,delivery:delivery)
        if resume { try await turn.continueActions(latest:latest) }
        return turn
    }

    func command(_ title: String, _ args: [String:CJ], in prompt: String) throws -> String {
        let row = try #require(prompt.split(separator:"\n").first { $0.contains(title) && $0.contains("input {") })
        let token = try #require(row.split(separator:" ").first)
        try #require(token.wholeMatch(of: /o[0-9]+-[0-9A-Fa-f]{8}/) != nil)
        let request = CJ.object(["op":.string("invoke_operation"),"handle":.string(String(token)),"input":.object(args)])
        return String(decoding:try JSONEncoder.sortedComponent(.object(["requests":.array([request])])),as:UTF8.self)
    }

    func approve(_ op: String, task: UUID) async throws -> ClaimedReply {
        let detail = try await service.operationDetails(task,device:f.owner)
        let row = try #require(detail.componentReview)
        try #require(row["review"]?["operation"] == .string(op))
        let action = OperationDecision(id:try row.identifier("operationID"),fingerprint:try row.field("digest"),
            sequence:try #require(detail.sequence),approve:true)
        await #expect(throws:(any Error).self) { try await service.decide(task,input:action,device:f.peer) }
        _ = try await service.decide(task,input:action,device:f.owner)
        await #expect(throws:(any Error).self) { try await service.decide(task,input:action,device:f.owner) }
        let claim = try #require(try await service.store.claimQueuedReply())
        try #require(claim.run.id == task)
        return claim
    }

    func finish(_ claim: ClaimedReply, turn: inout TurnSession,
                response: @escaping @Sendable ([String]) throws -> String) async throws -> String {
        let plan = try turn.plan(.reply,model:model)
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _,_ in throw ModelExecutionError.unavailable },
            localGenerate:{ request,_,_ in
                try #require(request.provider == .mlx && request.context.localOnly && request.apiKey == nil)
                let blocks = request.context.blocks.map(\.text)
                for secret in ["never-raw","fixture-repo","Bearer ","/private/","/Users/"] {
                    #expect(!blocks.joined().contains(secret))
                }
                return ModelOutput(text:try response(blocks),inputTokens:10,outputTokens:4)
            })
        let gateway = ModelGateway(host:service.host,store:service.store,chatGPT:service.chatGPT,
                                   localModels:library.library,client:client)
        let policy = DispatchPolicy(claim:claim,model:model,plan:plan,registry:registry)
        let result = try await gateway.invoke(policy)
        try await service.store.update { state in
            try state.completeReply(claim,model:model,result:result,trace:plan.trace)
        }
        return result.output.text
    }

    func readWeek() async throws -> String {
        let zone = String(repeating:"a",count:32) + "/" + String(repeating:"b",count:32)
        let cf = try await source("cloudflare",operations:["traffic"],resource:zone)
        let vc = try await source("vercel",operations:["deployments"],resource:"team_alpha/prj_Example")
        let gh = try await source("github",operations:["open-pulls","pull-page"],resource:"demo/sample")
        let cloud = try WeeklyPeer("cloudflare",in:f.root)
        defer { stopLoopbackServer(cloud.server) }
        let vercel = try WeeklyPeer("vercel",in:f.root)
        defer { stopLoopbackServer(vercel.server) }
        let repo = WeeklyRepository()
        let transport = cloud.transport, preview = vercel.transport
        let delivery = ComponentDelivery(transport:{ try await repo.respond($0) },
            testRunnerURL:executables.appending(path:"AidesComponentRunner"),testHostHandler:{ request in
                switch request.profile {
                case "cloudflare": return try await ServiceHost.execute(request,transport:transport)
                case "vercel": return try await ServiceHost.execute(request,adapters:[VercelTestAdapter.self],transport:preview)
                default: throw ComponentAdapterError.denied
                }
            })
        var claim = try await start("Review the last seven days of Cloudflare traffic, Vercel deployments and GitHub open PR updates in demo/sample. Cite each source.",selecting:[cf,vc,gh])
        var turn = try await session(claim,delivery:delivery)
        let steps: [(String,String,[String:CJ])] = [
            ("traffic","Requests, bytes",["days":.int(7)]),
            ("deployments","Read Vercel deployments",["days":.string("7")]),
            ("open-pulls","Find recent open pull requests",["resource":.string("demo/sample"),"state":.string("open"),"limit":.int(30)])
        ]
        for (op,title,input) in steps {
            let prompt = try turn.plan(.lookup,model:model).input.blocks.map(\.text).joined(separator:"\n")
            let request = try command(title,input,in:prompt)
            await #expect(throws:ApprovalWait.self) { try await turn.evaluate(request,latest:latest) }
            #expect(await repo.reads == 0)
            claim = try await approve(op,task:claim.run.id)
            turn = try await session(claim,delivery:delivery,resume:true)
        }
        let receipts = await latest().agentReceipts(claim.run.id)
        #expect(receipts.count == 3 && receipts.allSatisfy { $0.1["status"] == .string("ok") })
        #expect(await repo.reads == 1)
        return try await finish(claim,turn:&turn) { blocks in
            let rows = blocks.compactMap { try? JSONDecoder().decode(CJ.self,from:Data($0.utf8)) }
            let traffic = try #require(rows.first { $0["requests"] != nil })
            let builds = try #require(rows.first { $0["source"]?.text.contains("Vercel") == true })
            let pulls = try #require(rows.first { $0["pages"] != nil })
            let iso = ISO8601DateFormatter()
            for report in [traffic,builds] {
                let end = try #require(iso.date(from:report.field("end")))
                let start = try #require(iso.date(from:report.field("start")))
                try #require(end.timeIntervalSince(start) == 7 * 86_400 && report["status"] == .string("ok"))
            }
            let end = try #require(iso.date(from:builds.field("end")))
            try #require(pulls["partial"] == .bool(false))
            var recent = [CJ]()
            for item in try #require(pulls["items"]?.list) {
                guard let date = iso.date(from:item["updated"]?.text ?? "") else { continue }
                if date <= end && date > end.addingTimeInterval(-7 * 86_400) { recent.append(item) }
            }
            try #require(recent.count == 1)
            let pull = recent[0]
            let failed = try #require(builds["items"]?.list.first { $0["state"] == .string("ERROR") })
            try #require(pull["sha"] == failed["commit"] && failed["repository"] == .string("demo/sample"))
            let number = try #require(pull["number"]?.intValue)
            let requests = try #require(traffic["requests"]?.intValue)
            let errors = try #require(traffic["errors"]?.intValue)
            return try [
                "Weekly report · UTC · \(builds.field("start")) – \(builds.field("end"))",
                "\(traffic.field("source")) · \(traffic.field("start")) – \(traffic.field("end")) · \(requests) requests, \(errors) 5xx (adaptive)",
                "\(builds.field("source")) · \(failed.field("created")) · \(failed.field("id")) · \(failed.field("environment")) ERROR · \(failed.field("commit").prefix(8))",
                "GitHub · \(pull.field("updated")) · https://github.com/demo/sample/pull/\(number) · same head \(pull.field("sha").prefix(8))"
            ].joined(separator:"\n")
        }
    }
}

private extension WeeklyWorkspace {
    func grant(_ file: URL, to id: UUID, entry: String, resource: String, output: Bool = false) throws -> [String:CJ] {
        let grant = ComponentFileGrant(pin:try ComponentFilePin.choose(file,directory:output),
            actions:output ? ["create"] : ["read"],resource:resource,
            installation:id.uuidString,area:area,entry:entry,binding:nil)
        let token = UUID()
        try JSONEncoder().encode(grant).write(to:registry.data.appending(path:token.uuidString + ".file-grant"))
        return [output ? "output" : "source":.id(token)]
    }

    func document(_ summary: String) async throws -> URL {
        let folder = f.root.appending(path:"Selected")
        let file = folder.appending(path:"report.docx")
        try LocalImport.makeDirectory(folder)
        let id = try await install("documents")
        let files = try grant(folder,to:id,entry:"documents",resource:"source",output:true)
        let source = try await bind(id,"documents",["files","draft","save"],"source",files:files)
        let delivery = ComponentDelivery(transport:{ _ in throw ComponentAdapterError.denied })
        let claim = try await start("On the workspace host save the following approved summary as report.docx in the selected output folder.\n" + summary,selecting:[source])
        var turn = try await session(claim,delivery:delivery)
        func prompt(_ turn: inout TurnSession) throws -> String {
            try turn.plan(.lookup,model:model).input.blocks.map(\.text).joined(separator:"\n")
        }
        func result(_ command: String, _ prompt: String) throws -> CJ {
            let token = try #require(JSONDecoder().decode(CJ.self,from:Data(command.utf8))["requests"]?.list.first?["handle"]?.text)
            let prefix = token + " result "
            let line = try #require(prompt.split(separator:"\n").first { $0.hasPrefix(prefix) })
            return try JSONDecoder().decode(CJ.self,from:Data(line.dropFirst(prefix.count).utf8))
        }
        let list = try command("List selected files",[:],in:prompt(&turn))
        _ = try await turn.evaluate(list,latest:latest)
        let next = try prompt(&turn)
        let directory = try #require(result(list,next)["directory"])
        let lines = summary.components(separatedBy:"\n")
        let blocks: [CJ] = lines.enumerated().map { i,text in
            .object(["type":.string("paragraph"),"text":.string(text),"style":.string(i == 0 ? "Heading1" : "Normal")])
        }
        let draft = try command("Stage a styled DOCX",["name":.string("report.docx"),
            "params":.object(["blocks":.array(blocks)])],in:next)
        _ = try await turn.evaluate(draft,latest:latest)
        let ready = try prompt(&turn)
        let staged = try #require(result(draft,ready)["file"])
        let save = try command("Save a reviewed DOCX",["directory":directory,"name":.string("report.docx"),"handle":staged],in:ready)
        await #expect(throws:ApprovalWait.self) { try await turn.evaluate(save,latest:latest) }
        #expect(!FileManager.default.fileExists(atPath:file.path))
        let resumed = try await approve("save",task:claim.run.id)
        var final = try await session(resumed,delivery:delivery,resume:true)
        let data = try Data(contentsOf:file)
        let digest = LocalImport.digest(data)
        try #require(staged["digest"] == .string(digest))
        _ = try await finish(resumed,turn:&final) { messages in
            let receipts = messages.compactMap { try? JSONDecoder().decode(CJ.self,from:Data($0.utf8)) }
            try #require(receipts.contains { $0["items"]?.list.first?["digest"] == .string(digest) })
            return "Saved report.docx"
        }
        let inspect = try FormatInvocation(profile:"docx",action:"inspect",input:.object([
            "handle":.string(String(repeating:"a",count:64)),"params":.object(["structure":.bool(true)])]))
        let reopened = try await inspect.run([data],directory:executables,check:{})
        try #require(reopened.result["paragraphs"]?.list.compactMap { $0["text"]?.text } == lines)
        #expect(try FileManager.default.contentsOfDirectory(atPath:folder.path) == ["report.docx"])
        print("DOCX reopened with \(lines.count) paragraphs, \(data.count) bytes, sha256 \(digest)")
        return file
    }
}

struct WeeklyReportTests {
    @Test(.enabled(if: archives != nil)) func report() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try await WeeklyWorkspace(f)
        let report = try await workspace.readWeek()
        for expected in ["700 requests, 14 5xx","dpl_Error","production ERROR","/pull/81"] {
            #expect(report.contains(expected))
        }
        #expect(!report.contains("/pull/82"))
        _ = try await workspace.document(report)
        print("WEEKLY SYNTHETIC\n" + report)
    }
}
#endif
