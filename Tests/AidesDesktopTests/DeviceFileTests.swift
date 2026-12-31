import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DeviceFileTests {
    @Test func folderSafetyAndReceipts() throws {
        let base = URL(fileURLWithPath:"/private/tmp").appending(path:"aides-files-" + UUID().uuidString)
        let root = base.appending(path:"selected"), ledger = base.appending(path:"ledger")
        let fm = FileManager.default
        try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:base) }
        let secret = base.appending(path:"protected")
        try Data("secret".utf8).write(to:secret)
        try fm.createSymbolicLink(at:root.appending(path:"escape.pdf"),withDestinationURL:secret)
        for name in ["first.pdf","second.pdf","other.txt"] { try Data(name.utf8).write(to:root.appending(path:name)) }
        let chat = Chat(title:"Test",role:.task)
        func open() throws -> DeviceFolder {
            try DeviceFolder(url:root,workspace:UUID(),device:UUID(),chat:chat,protected:[secret.path])
        }
        let folder = try open()
        #expect(!folder.grant.listing.contains { $0.name == "escape.pdf" })
        #expect(throws:(any Error).self) {
            try DeviceFolder(url:base,workspace:UUID(),device:UUID(),chat:chat,protected:[secret.path])
        }
        for name in ["../a","a/b",".ssh","a\\b","a:b","bad\nname"] { #expect(!FileAction.leaf(name)) }
        func ticket(_ op:FileAction,_ step:FileStep,_ bytes:Data? = nil) -> FileTicket {
            let basis = FileBasis(run:UUID(),caller:UUID(),origin:UUID(),grant:folder.grant,policy:nil,action:op,steps:[step],data:bytes)
            var result = FileTicket(basis,fingerprint:"fixture")
            result.status = .dispatched
            result.dispatch = UUID()
            result.approver = UUID()
            return result
        }
        func perform(_ t:FileTicket,_ data:Data? = nil) throws -> FileOutcome {
            try folder.execute(t,index:0,payload:data,protected:[secret.path],ledger:ledger).0.result
        }
        let markdown = Data("report".utf8)
        let save = ticket(.save,.init(name:"report.md"),markdown)
        #expect(try perform(save,markdown) == .done)
        #expect(try perform(save,markdown) == .done)
        #expect(try perform(ticket(.save,.init(name:"report.md"),markdown),markdown) == .skipped)
        #expect(try perform(ticket(.save,.init(name:"bad.md"),markdown),Data()) == .failed)
        #expect(!fm.fileExists(atPath:root.appending(path:"bad.md").path))
        try Data("modified".utf8).write(to:root.appending(path:"report.md"))
        #expect(try perform(save,markdown) == .unknown)
        let entry = try #require(folder.grant.listing.first { $0.name == "first.pdf" })
        let read = ticket(.read,.init(source:entry,name:entry.name))
        #expect(try folder.execute(read,index:0,payload:nil,protected:[],ledger:ledger).1 == Data(entry.name.utf8))
        let move = ticket(.organize,.init(source:entry,name:entry.name,folder:"PDF"))
        #expect(try perform(move) == .done)
        #expect(try perform(move) == .done)
        let old = try #require(folder.grant.listing.first { $0.name == "second.pdf" })
        let note = try #require(folder.grant.listing.first { $0.name == "other.txt" })
        #expect(try perform(ticket(.rename,.init(source:note,name:"renamed.txt"))) == .done)
        #expect(try Data(contentsOf:root.appending(path:"renamed.txt")) == Data("other.txt".utf8))
        #expect(try perform(ticket(.folder,.init(name:"Output"))) == .done)
        #expect(try perform(ticket(.folder,.init(name:"Output"))) == .skipped)
        try Data("changed".utf8).write(to:root.appending(path:old.name))
        #expect(try perform(ticket(.rename,.init(source:old,name:"moved.pdf"))) == .failed)
        #expect(try Data(contentsOf:secret) == Data("secret".utf8))
    }

    private struct Pair:Decodable {
        let workspace,area,project,chat,run:UUID
        let artifact: UUID?
        let host,peer:AccountCredential
        let port:Int
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_FILE_PAIR"] != nil))
    func pairedFileDelivery() async throws {
        let file = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_FILE_PAIR"]))
        let pair = try JSONDecoder().decode(Pair.self,from:Data(contentsOf:file))
        let base = file.deletingLastPathComponent()
        let root = base.appending(path:"MacBook"), ledger = base.appending(path:"ledger")
        let fm = FileManager.default
        try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try fm.createDirectory(at:root.appending(path:"PDF"),withIntermediateDirectories:false)
        for name in ["a.pdf","b.pdf","c.pdf","note.txt","PDF/a.pdf"] {
            try Data(name.utf8).write(to:root.appending(path:name))
        }
        try fm.createSymbolicLink(at:root.appending(path:"escape.pdf"),withDestinationURL:base)
        let chat = Chat(title:"F1",role:.task,projectID:pair.project,areaID:pair.area,id:pair.chat)
        let endpoint = try ServerEndpoint("http://127.0.0.1:\(pair.port)")
        let host = ServerClient(endpoint:endpoint,credential:pair.host)
        let peer = ServerClient(endpoint:endpoint,credential:pair.peer)
        func call(_ client:ServerClient,_ request:DeviceCall) async throws -> DeviceReply {
            try await client.post(["device-files"],body:request)
        }
        func laptop(_ reply: DeviceReply) throws -> DeviceProfile {
            try #require(reply.board.profiles.first { $0.id == pair.peer.deviceID })
        }
        var registration = DeviceCall(.register,workspace:pair.workspace)
        registration.profile = DeviceProfile(pair.peer.deviceID, alias: "Laptop")
        let initial = try laptop(await call(peer, registration))
        #expect(initial.online && initial.grant == nil && initial.folderRequest == nil)
        var ask = DeviceCall(.access, workspace: pair.workspace)
        ask.edit = .init(.requestFolder, target: initial.id, revision: initial.folderRevision, chat: chat)
        let pendingFolder = try laptop(await call(host, ask))
        #expect(pendingFolder.folderRequest?.requester == pair.host.deviceID)
        #expect(pendingFolder.folderRevision != initial.folderRevision && pendingFolder.grant == nil)
        let folder = try DeviceFolder(url: root, workspace: pair.workspace, device: pair.peer.deviceID, chat: chat,
                                      protected: [ledger.path], version: pendingFolder.folderRevision)
        var publish = DeviceCall(.access, workspace: pair.workspace)
        publish.edit = .init(.publishFolder, target: initial.id, revision: pendingFolder.folderRevision, chat: chat,
                             folder: folder.grant)
        await #expect(throws: (any Error).self) { try await call(host, publish) }
        let published = try laptop(await call(peer, publish))
        #expect(published.folderRequest == nil && published.grant == folder.grant)
        #expect(published.samplingID == initial.samplingID)
        let refreshed = try laptop(await call(peer, registration))
        #expect(refreshed.grant == folder.grant && refreshed.folderRevision == published.folderRevision)
        func request(_ action:DeviceCall.Action,_ t:FileTicket) -> DeviceCall {
            var c = DeviceCall(action,workspace:pair.workspace)
            c.decision = .init(id:t.id,fingerprint:t.fingerprint,sequence:t.sequence,approve:true)
            c.dispatch = t.dispatch
            c.index = t.outcomes.firstIndex(of:.ready)
            return c
        }
        func last(_ client:ServerClient,_ request:DeviceCall) async throws -> FileTicket {
            let r = try await call(client,request)
            return try #require(r.board.tickets.last)
        }
        func propose(_ op:FileAction,_ name:String) async throws -> FileTicket {
            var c = DeviceCall(.plan,workspace:pair.workspace)
            c.run = pair.run
            c.operation = op
            if op == .save { c.artifact = pair.artifact }
            c.name = name
            c.source = "pdf"
            c.target = pair.peer.deviceID
            c.grant = folder.grant.version
            return try await last(peer,c)
        }
        let pending = try await propose(.save,"received.md")
        let approval = request(.decide,pending)
        let authorized = try await last(host,approval)
        await #expect(throws:(any Error).self) { try await call(peer,approval) }
        await #expect(throws:(any Error).self) { try await call(host,request(.claim,authorized)) }
        let t = try await last(peer,request(.claim,authorized))
        #expect(t.approver == pair.host.deviceID && t.basis.origin == pair.peer.deviceID)
        #expect(t.basis.artifact == pair.artifact)
        let response = try await call(peer,request(.check,t))
        let bytes = try #require(response.data)
        let written = try folder.execute(t,index:0,payload:bytes,protected:[],ledger:ledger).0
        #expect(written.result == .done)
        if ProcessInfo.processInfo.environment["AIDES_FILE_RESTART"] == "1" {
            try Data().write(to:base.appending(path:"awaiting-ack"))
            let ready = base.appending(path:"restarted")
            for _ in 0..<200 {
                if fm.fileExists(atPath:ready.path) { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            try #require(fm.fileExists(atPath:ready.path))
            let replay = try await call(peer,request(.check,t))
            #expect(replay.board.tickets.contains(t) && replay.data == bytes)
        }
        let again = try folder.execute(t,index:0,payload:bytes,protected:[],ledger:ledger).0
        #expect(again.stamp == written.stamp && again.digest == written.digest)
        #expect(try Data(contentsOf: root.appending(path: "received.md")) == bytes)
        var receipt = request(.receipt,t)
        receipt.digest = again.digest
        receipt.outcome = again.result
        let end = try await last(peer,receipt)
        #expect(end.status == .verified)
        await #expect(throws:(any Error).self) { try await call(peer,receipt) }
        let batch = try await propose(.organize,"PDF")
        #expect(batch.basis.steps.count == 3 && batch.outcomes.first == .skipped)
        try Data("changed".utf8).write(to:root.appending(path:"b.pdf"))
        try Data().write(to:root.appending(path:"later.pdf"))
        let approved = try await last(host,request(.decide,batch))
        var live = try await last(peer,request(.claim,approved))
        while let index = live.outcomes.firstIndex(of:.ready) {
            _ = try await call(peer,request(.check,live))
            let r = try folder.execute(live,index:index,payload:nil,protected:[],ledger:ledger).0
            var reply = request(.receipt,live)
            reply.outcome = r.result
            live = try await last(peer,reply)
        }
        #expect(live.outcomes == [.skipped,.failed,.done])
        #expect(fm.fileExists(atPath:root.appending(path:"later.pdf").path))
        var readPlan = DeviceCall(.plan,workspace:pair.workspace)
        readPlan.run = pair.run
        readPlan.operation = .read
        readPlan.source = "note.txt"
        readPlan.target = pair.peer.deviceID
        readPlan.grant = folder.grant.version
        let read = try await last(host,readPlan)
        let ready = try await last(peer,request(.decide,read))
        let reading = try await last(peer,request(.claim,ready))
        _ = try await call(peer,request(.check,reading))
        let (readResult,contents) = try folder.execute(reading,index:0,payload:nil,protected:[],ledger:ledger)
        var sent = request(.receipt,reading)
        sent.data = contents
        sent.digest = readResult.digest
        sent.outcome = readResult.result
        let done = try await last(peer,sent)
        await #expect(throws:(any Error).self) { try await call(peer,request(.view,done)) }
        let view = try await call(host,request(.view,done))
        #expect(view.data == Data("note.txt".utf8))
        let duplicate = try await call(host,request(.view,done))
        #expect(duplicate.data == nil)
        print("PASS F2 read requires the requesting identity and permits one private preview")
        let third = try await propose(.folder,"Example")
        let cancelled = try await last(host,request(.cancel,third))
        #expect(cancelled.status == .denied)
        let fourth = try await propose(.folder,"Another")
        var clear = DeviceCall(.access, workspace: pair.workspace)
        clear.edit = .init(.clearFolder, target: published.id, revision: published.folderRevision)
        let cleared = try laptop(await call(host, clear))
        #expect(cleared.grant == nil && cleared.folderRevision != published.folderRevision)
        #expect(cleared.samplingID == initial.samplingID)
        let reconnected = try laptop(await call(peer, registration))
        #expect(reconnected.online && reconnected.grant == nil && reconnected.samplingID == initial.samplingID)
        await #expect(throws: (any Error).self) { try await call(peer, publish) }
        await #expect(throws:(any Error).self) { try await call(host,request(.decide,fourth)) }
        print("PASS D2 F2 owner approval, claim isolation, digest replay, frozen batch, conflict, mutation, cancellation, revocation")
    }
}
