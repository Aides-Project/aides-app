#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GoogleDriveWorkspaceTests {
    typealias Client = GoogleDriveLoginTests.Client

    static func archive() throws -> LocalImport {
        if let path = ProcessInfo.processInfo.environment["AIDES_TEST_GOOGLE_DRIVE_ARCHIVE"] {
            return try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
        }
        var files = try GoogleDriveContractTests.archive().files
        let manifest = try #require(files["component.json"])
        var metadata = try #require(JSONDecoder().decode(CJ.self,from:manifest).objectValue)
        metadata["views"] = .array([.object(["id":.string("files"),"name":.string("Files"),
            "entry":.string("views/files.json"),"requires":.array([.string("connector:googledrive")])])])
        files["component.json"] = try JSONEncoder().encode(CJ.object(metadata))
        let definition = try #require(files["connector/googledrive.json"])
        let operations = try JSONDecoder().decode(CJ.self,from:definition)["operations"]?.list ?? []
        var state = [String:CJ]()
        let actions = try ["details","preview","upload","download","read","export"].map { name -> CJ in
            let op = try #require(operations.first { $0["id"] == .string(name) })
            var input = [String:CJ]()
            for field in op["input"]?["required"]?.strings ?? [] {
                state[field] = .string("")
                input[field] = .string("$state." + field)
            }
            return .object(["id":.string(name == "export" ? "exportpdf":name),
                            "operation":.string(name),"input":.object(input)])
        }
        let sources = ["browse","list"].map { CJ.object(["id":.string($0),"operation":.string($0)]) }
        files["views/files.json"] = try JSONEncoder().encode(CJ.object([
            "title":.string("Files"),"state":.object(state),"actions":.array(actions),"dataSources":.array(sources),
            "layout":.array([.object(["type":.string("text"),"text":.string("Drive")])])
        ]))
        return LocalImport(source:try TaskBasis.fingerprint(files),files:files)
    }

    @Test func pairedDriveView() async throws {
        try await GmailTests().loopback { peer in
            try peer.scenario("drive")
            let review = GoogleDriveOAuthTests.human
            let auth = try OAuthCoordinator(providers:[GoogleDriveOAuth.profile(review)],transport:peer.transport)
            try await GoogleDriveOAuth.$reviewed.withValue(review) {
                try await OAuthCoordinator.$current.withValue(auth) {
                    try await FileCopyEndpoint.$transport.withValue(peer.transport) {
                        let client = try await Client(peer.root,archive:Self.archive())
                        try await exercise(client,peer:peer)
                    }
                }
            }
        }
    }

    private func exercise(_ client: Client, peer: GmailTests.Peer) async throws {
        let f = client.f, workspace = client.workspace, installation = client.installation
        let connection = try await client.connect(.view).identifier("connection")
        let service = f.service, area = f.area.id, owner = f.owner.id, remote = f.remote.id
        try await service.store.update { state in
            state.components.areaMembers?[area,default:[]].append(installation.uuidString)
        }
        let request: [String:CJ] = ["workspaceID":.id(workspace),"installation":.id(installation),
            "connection":.id(connection),"area":.id(area),"offset":.int(0)]
        let choices = try await f.manage("googleDriveChoices",request,as:remote)
        #expect(choices["items"]?.list.map { $0["id"]?.text ?? "" } == ["Folder","Blob"])
        var selected = request
        selected["selectedID"] = .string("Folder")
        _ = try await f.manage("googleDriveChoices",selected,as:remote)
        var raw: [String:CJ] = ["installation":.id(installation),"area":.id(area),"kind":.string("connector"),
            "entry":.string("googledrive"),"connection":.id(connection),"resources":.array([.string("Folder")]),
            "operations":.array((GoogleDriveService.routes.map(\.operation) + ["list","read"]).map(CJ.string))]
        // A different paired device cannot consume the originating device's choice.
        await #expect(throws:(any Error).self) { try await f.manage("bind",["binding":.object(raw)],as:owner) }
        _ = try await f.manage("googleDriveChoices",selected,as:owner)
        let output = peer.root.appending(path:"dest")
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:false)
        let grant = try ComponentFileGrant(pin:ComponentFilePin.choose(output,directory:true),actions:["create"],
            resource:"Folder",installation:installation.uuidString,area:area,entry:"googledrive",binding:nil)
        let token = UUID()
        try JSONEncoder().encode(grant).write(to:client.gateway.registry.data.appending(path:token.uuidString + ".file-grant"))
        raw["fileTokens"] = .object(["output":.id(token)])
        _ = try await f.manage("bind",["binding":.object(raw)],as:owner)
        let source = try #require(await service.store.snapshot().bindings?.last)
        let view = CJ.object(["installation":.id(installation),"area":.id(area),"kind":.string("view"),
                              "entry":.string("files"),"connector":.id(source.id)])
        _ = try await f.manage("bind",["binding":view],as:remote)
        let page = try #require(await service.store.snapshot().bindings?.last)

        func call(_ op: String, _ input: [String:CJ] = [:], id: UUID = UUID()) async throws -> CJ {
            try await service.invokePage(.object(["action":.string(op == "approve" ? "approve":"invoke"),
                "workspaceID":.id(workspace),"hostCapabilities":HostCapability.advertisement,
                "binding":.id(page.id),"version":.int(page.version),"area":.id(area),"operation":.string(op),
                "source":.string(op == "export" ? "exportpdf":op),"approval":.id(id),"allow":.bool(true),
                "requestID":.id(id),"presentationVersion":.int(4),"readOnly":.bool(["browse","list"].contains(op)),
                "input":.object(input)]),device:remote)
        }
        func approve(_ op: String, _ input: [String:CJ]) async throws -> CJ {
            let id = UUID()
            #expect(try await call(op,input,id:id)["status"] == .string("waiting"))
            return try #require(try await call("approve",id:id)["data"])
        }
        let results = try #require(try await call("browse")["data"])
        #expect(results["canAdd"] == .bool(true))
        let doc = try #require(results["items"]?.list.first { $0["id"] == .string("Doc") })
        #expect(doc["size"] == nil && doc["exportFormats"] == .array([.string("pdf")]))
        let local = try #require(try await call("list",["limit":.int(50),"offset":.int(0)])["data"]?["directory"])
        var args = ["resource":CJ.string("Folder"),"id":.string("Doc"),"version":try #require(doc["version"]),
                    "name":.string("Minutes.pdf"),"format":.string("pdf"),"directory":local]
        let exported = try await approve("export",args)
        #expect(exported["items"]?.list.first?["status"] == .string("ok"))
        #expect(try Data(contentsOf:output.appending(path:"Minutes.pdf")) == Data("%PDF-copy".utf8))
        await #expect(throws:(any Error).self) { try await call("export",args) }
        let blob = try #require(results["items"]?.list.first { $0["id"] == .string("Blob") })
        args = ["resource":.string("Folder"),"id":.string("Blob"),"version":try #require(blob["version"])]
        #expect(try await approve("preview",args)["size"] == .int(5))
        args["directory"] = local
        args["name"] = .string("file.txt")
        #expect(try await approve("download",args)["items"]?.list.first?["status"] == .string("ok"))
        #expect(try Data(contentsOf:output.appending(path:"file.txt")) == Data("hello".utf8))
        try peer.scenario("drive-limited")
        #expect(try await call("browse")["data"]?["status"] == .string("rateLimited"))
        try peer.scenario("drive-private")
        #expect(try await call("browse")["data"]?["status"] == .string("restricted"))
        try peer.scenario("drive")
        try await copy(client)
        _ = try await f.manage("disconnect",["workspaceID":.id(workspace),"connection":.id(connection)],as:owner)
        await #expect(throws:(any Error).self) { try await call("browse") }
        await #expect(throws:(any Error).self) { try await f.manage("googleDriveChoices",request,as:remote) }
        #expect(try Data(contentsOf:output.appending(path:"file.txt")) == Data("hello".utf8))
    }

    private func copy(_ client: Client) async throws {
        let service = client.f.service, area = client.f.area.id, device = client.f.remote.id
        let workspace = client.workspace
        let locations = try await service.fileLocation(.init(workspace:workspace,area:area),device:device)
        let root = try #require(locations.locations.first { $0.provider == .googledrive }?.reference)
        let listing = try await service.fileLocation(.init(workspace:workspace,area:area,reference:root,action:.browse),device:device)
        let file = try #require(listing.items.first { $0.name == "file.txt" })
        #expect(FileCopyPlan.supports(file))
        let doc = try #require(listing.items.first { $0.name == "Minutes" })
        #expect(!FileCopyPlan.supports(doc) && !doc.actions.contains(.preview))
        let plan = FileCopyPlan(source:root,item:file.id,target:root,name:"clone.txt")
        let pending = try await service.fileCopy(.prepare(plan),device:device)
        let id = try #require(pending.id), grant = try #require(pending.review?.approval)
        let vote = FileCopyRequest.approve(workspace:workspace,id:id,approval:grant)
        var reply = try await service.fileCopy(vote,device:device)
        for _ in 0..<300 {
            if !reply.status.running { break }
            try await Task.sleep(for:.milliseconds(30))
            reply = try await service.fileCopy(.status(workspace:workspace,id:id),device:device)
        }
        #expect(reply.status == .verified)
        await #expect(throws:(any Error).self) { try await service.fileCopy(vote,device:device) }
    }
}
#endif
