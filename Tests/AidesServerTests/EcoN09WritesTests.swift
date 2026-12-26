import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN09WritesTests {
    @Test func conditionalRevisionsAndBlockDigests() throws {
        let root = try DropboxItem(DropboxPeer.root,scope:"test")
        let file = try DropboxItem(DropboxPeer.file,scope:"test",parent:root)
        let bytes = Data("abc".utf8)
        #expect(DropboxAPI.contentHash(bytes) == file.hash)
        #expect(DropboxAPI.contentHash(Data(count:(4 << 20) + 1)) ==
                "14a4d47f23a30177885d9820122f17d2d3a55fe63f7f5c27b95f689e0b2accd6")
        #expect(DropboxAPI.contentHash(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let upload = try DropboxAPI.uploadArgs(parent:root,name:"A.txt",replacing:nil,data:bytes)
        #expect(upload["mode"] == .string("add"))
        #expect(upload["autorename"] == .bool(false))
        #expect(upload["strict_conflict"] == .bool(true))
        let replace = try DropboxAPI.uploadArgs(parent:root,name:"A.txt",replacing:file,data:bytes)
        #expect(replace["mode"] == .object([".tag":.string("update"),"update":.string("123456789a")]))
        #expect(throws:ComponentAdapterError.conflict) {
            try DropboxAPI.uploadArgs(parent:root,name:"Other.txt",replacing:file,data:bytes)
        }
        for bad in ["","..","/tmp","a/b","a\nb","a\\b","\u{202E}txt"] {
            #expect(throws:ComponentAdapterError.invalid) { try DropboxItem.leaf(bad) }
        }
    }

    @Test func downloadChecksResponseMetadataAndContents() async throws {
        let file = try DropboxItem(DropboxPeer.file,scope:"test")
        let header = try String(decoding:JSONEncoder().encode(DropboxPeer.file),as:UTF8.self)
        for payload in ["abc","xyz","a"] {
            let api = try DropboxPeer.api { command,path,headers,_ in
                guard case let .dropboxDownload(args) = command else { throw ComponentAdapterError.invalid }
                #expect(args == .object(["path":.string("id:doc"),"rev":.string("123456789a")]))
                #expect(path == ["2","files","download"])
                #expect(headers.isEmpty)
                return ServiceResponse(status:200,headers:["dropbox-api-result":header],body:Data(payload.utf8))
            }
            if payload == "abc" {
                #expect(try await api.bytes(file) == Data("abc".utf8))
            } else {
                await #expect(throws:(any Error).self) { try await api.bytes(file) }
            }
        }
    }

    @Test func partialDownloadNeverProducesBytesOrRetries() async throws {
        let count = (4 << 20) + 1
        let fixture = DropboxPeer.change(DropboxPeer.file,["size":.int(count)])
        let file = try DropboxItem(fixture,scope:"test")
        let header = try String(decoding:JSONEncoder().encode(fixture),as:UTF8.self)
        let api = try DropboxPeer.api { _,_,headers,_ in
            if headers["Range"] == "bytes=0-4194303" {
                return ServiceResponse(status:206,headers:["dropbox-api-result":header,
                    "content-range":"bytes 0-4194303/4194305"],body:Data(count:4 << 20))
            }
            #expect(headers["Range"] == "bytes=4194304-4194304")
            throw ServiceTransportError.connection
        }
        await #expect(throws:ServiceTransportError.connection) { try await api.bytes(file) }
    }

    @Test func collisionOrDenialNeverCreatesAFile() async throws {
        for status in [200,401,403,429,503] {
            let peer = try DropboxPeer([
                .init("2/files/get_metadata",.object(["path":.string("/Project/A.txt"),
                      "include_deleted":.bool(false)]),DropboxPeer.file,status:status)
            ])
            let root = try DropboxItem(DropboxPeer.root,scope:"test")
            await #expect(throws:(any Error).self) {
                try await peer.handle().upload(Data("new".utf8),name:"A.txt",parent:root,path:"")
            }
            #expect(await peer.steps.isEmpty)
        }
    }
}
