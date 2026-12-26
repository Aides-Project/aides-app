import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor DropboxTransferPeer {
    enum Outcome { case verified, race, interrupted, mismatch }
    let outcome: Outcome
    var writes = 0
    var reads = 0
    init(_ outcome:Outcome) { self.outcome = outcome }
    func respond(_ command:ServiceCommand, _ route:[String]) throws -> ServiceResponse {
        let name = route.joined(separator:"/")
        switch command {
        case .query(let args):
            #expect(name == "2/files/get_metadata")
            switch args["path"]?.stringValue {
            case "/Project/A.txt":
                guard writes == 0 else { throw ComponentAdapterError.failed }
                return try DropboxPeer.json(.object(["error":.object([".tag":.string("path"),
                    "path":.object([".tag":.string("not_found")])])]),status:409)
            case "id:project": return try DropboxPeer.json(DropboxPeer.root)
            case "id:doc":
                guard writes == 1 else { throw ComponentAdapterError.failed }
                return try DropboxPeer.json(DropboxPeer.file)
            default: throw ComponentAdapterError.failed
            }
        case .dropboxUpload(let args,let bytes):
            #expect(name == "2/files/upload")
            #expect(args["path"] == .string("/Project/A.txt") && args["strict_conflict"] == .bool(true))
            #expect(args["content_hash"] == DropboxPeer.file["content_hash"])
            #expect(bytes == Data("abc".utf8))
            writes += 1
            if outcome == .race {
                #expect(args["mode"]?["update"] == .string("1234567899"))
                return try DropboxPeer.json(.object(["error":.object([".tag":.string("path"),
                    "path":.object([".tag":.string("conflict")])])]),status:409)
            }
            #expect(args["mode"] == .string("add"))
            guard outcome != .interrupted else { throw ServiceTransportError.connection }
            return try DropboxPeer.json(DropboxPeer.file)
        case .dropboxDownload(let args):
            #expect(name == "2/files/download")
            #expect(args == .object(["path":.string("rev:123456789a")]))
            reads += 1
            let header = try String(decoding:JSONEncoder().encode(DropboxPeer.file),as:UTF8.self)
            return ServiceResponse(status:200,headers:["dropbox-api-result":header],
                                   body:Data((outcome == .mismatch ? "xyz" : "abc").utf8))
        default: throw ComponentAdapterError.failed
        }
    }
}

struct EcoN09RoundTripTests {
    @Test func oneWriteOnlyOnLostReplyConcurrentChangeAndDigestMismatch() async throws {
        let root = try DropboxItem(DropboxPeer.root,scope:"test")
        let older = try DropboxItem(DropboxPeer.change(DropboxPeer.file,["rev":.string("1234567899")]),scope:"test")
        for scenario: DropboxTransferPeer.Outcome in [.verified,.race,.interrupted,.mismatch] {
            let peer = DropboxTransferPeer(scenario)
            let api = try DropboxPeer.api { command,path,_,_ in try await peer.respond(command,path) }
            do {
                let receipt = try await api.upload(Data("abc".utf8),name:"A.txt",parent:root,path:"",
                                                   replacing:scenario == .race ? older : nil)
                #expect(scenario == .verified)
                #expect(receipt.rev == "123456789a")
            } catch let error as ComponentAdapterError {
                #expect(scenario == .race || scenario == .mismatch)
                #expect(error == .conflict)
            } catch ServiceTransportError.connection {
                #expect(scenario == .interrupted)
            }
            #expect(await peer.writes == 1)
            let expected = scenario == .verified || scenario == .mismatch ? 1 : 0
            #expect(await peer.reads == expected)
        }
    }

    @Test func noHistoryFromOldNamesOrOtherParents() async throws {
        let file = try DropboxItem(DropboxPeer.file,scope:"test")
        let args = CJ.object(["path":.string("id:doc"),"mode":.string("id"),"limit":.int(100)])
        let old = DropboxPeer.change(DropboxPeer.file,["rev":.string("1234567899"),"path_lower":.string("/other/a.txt")])
        let result = CJ.object(["is_deleted":.bool(false),"entries":.array([DropboxPeer.file,old])])
        let peer = try DropboxPeer([.init("2/files/list_revisions",args,result)])
        let history = try await peer.handle().history(file,folder:"")
        #expect(history.partial && history.rows.count == 1)
        #expect(history.rows.first?["version"] == .string("123456789a"))
    }

    @Test func createFolderReadbackAndUnsharedRootPin() async throws {
        let root = try DropboxItem(DropboxPeer.root,scope:"test")
        let nested = DropboxPeer.change(DropboxPeer.root,["path_lower":.string("/shared/project"),
                                                         "path_display":.string("/Shared/Project")])
        func get(_ key:String) -> CJ {
            .object(["path":.string(key),"include_deleted":.bool(false),"include_has_explicit_shared_members":.bool(true)])
        }
        let moved = try DropboxPeer([.init("2/files/get_metadata",get("id:project"),nested)])
        await #expect(throws:ComponentAdapterError.conflict) { try await moved.handle().resolve("") }
        let child = CJ.object([".tag":.string("folder"),"id":.string("id:child"),"name":.string("Child"),
                              "path_lower":.string("/project/child"),"path_display":.string("/Project/Child")])
        let missing = CJ.object(["error":.object([".tag":.string("path"),"path":.object([".tag":.string("not_found")])])])
        let peer = try DropboxPeer([
            .init("2/files/get_metadata",get("id:project"),DropboxPeer.root),
            .init("2/files/get_metadata",.object(["path":.string("/Project/Child"),"include_deleted":.bool(false)]),missing,status:409),
            .init("2/files/get_metadata",get("id:project"),DropboxPeer.root),
            .init("2/files/create_folder_v2",.object(["path":.string("/Project/Child"),"autorename":.bool(false)]),
                  .object(["metadata":child])),
            .init("2/files/get_metadata",get("id:project"),DropboxPeer.root),
            .init("2/files/get_metadata",get("id:child"),child)
        ])
        let input = CJ.object(["name":.string("Child"),"folderVersion":.string(root.version)])
        let result = try await peer.handle().change(input,operation:"mkdir",folder:"")
        #expect(result.0.id == "id:child" && result.0.directory)
        #expect(await peer.steps.isEmpty)
    }
}
