import AidesCore
import CryptoKit
import Foundation

extension DropboxAPI {
    static let byteLimit = 32 << 20

    /// Dropbox hashes 4 MiB blocks, then hashes the concatenated raw digests.
    /// The local Files receipt separately uses SHA-256 of the entire document.
    static func contentHash(_ bytes: Data) -> String {
        var outer = SHA256()
        let block = 4 << 20
        for start in stride(from:bytes.startIndex,to:bytes.endIndex,by:block) {
            outer.update(data:Data(SHA256.hash(data:bytes[start..<min(start+block,bytes.endIndex)])))
        }
        return outer.finalize().map { String(format:"%02x",$0) }.joined()
    }

    static func uploadArgs(parent: DropboxItem, name: String, replacing: DropboxItem?, data: Data) throws -> CJ {
        guard data.count <= byteLimit, parent.directory else { throw ComponentAdapterError.limit }
        let destination = parent.display + "/" + (try DropboxItem.leaf(name))
        guard destination.utf8.count <= 4096 else { throw ComponentAdapterError.limit }
        var mode: CJ = .string("add")
        if let replacing {
            guard let revision = replacing.rev, replacing.downloadable, !replacing.locked,
                  replacing.display.utf8.elementsEqual(destination.utf8) else { throw ComponentAdapterError.conflict }
            mode = .object([".tag":.string("update"),"update":.string(revision)])
        }
        return .object(["path":.string(destination),"mode":mode,"strict_conflict":.bool(true),
                        "autorename":.bool(false),"content_hash":.string(contentHash(data))])
    }

    func bytes(_ file: DropboxItem) async throws -> Data {
        guard file.size <= Self.byteLimit else { throw ComponentAdapterError.limit }
        guard let revision = file.rev, file.downloadable else { throw ComponentAdapterError.denied }
        let args = CJ.object(["path":.string(file.id),"rev":.string(revision)])
        var data = Data()
        let step = 4 << 20
        repeat {
            try Task.checkCancellation()
            let range = data.count..<min(data.count + step,file.size)
            let split = file.size > step
            let fields = split ? ["Range":"bytes=\(range.lowerBound)-\(range.upperBound - 1)"] : [:]
            let response = try await send(.dropboxDownload(args),["2","files","download"],fields,max(range.count,16384))
            try response.requireSuccess()
            guard let header = response.headers["dropbox-api-result"],
                  let metadata = try? ComponentJSONDocument.decode(Data(header.utf8),path:"dropbox.download"),
                  try DropboxItem(metadata,scope:scope,tag:"file") == file
            else { throw ComponentAdapterError.conflict }
            if split {
                data.append(try response.chunk(range:range,total:file.size))
            } else {
                guard response.status == 200, response.body.count == file.size else { throw ComponentAdapterError.invalid }
                data = response.body
            }
        } while data.count < file.size
        guard Self.contentHash(data) == file.hash else { throw ComponentAdapterError.conflict }
        return data
    }

    /// A conclusive 409 path/not_found is the only successful vacancy test.
    /// The subsequent create must still use the provider's no-clobber mode.
    func vacant(_ name: String, parent: DropboxItem) async throws {
        let path = parent.display + "/" + (try DropboxItem.leaf(name))
        guard path.utf8.count <= 4096 else { throw ComponentAdapterError.limit }
        do {
            _ = try await rpc(["get_metadata"],["path":.string(path),"include_deleted":.bool(false)])
        } catch DropboxIssue.missing { return }
        throw ComponentAdapterError.conflict
    }

    func confirm(_ reply: DropboxItem, parent: DropboxItem, path: String, name: String) async throws {
        guard reply.name.utf8.elementsEqual(name.utf8), try await resolve(path) == parent,
              try await item(reply.id,in:parent) == reply else { throw ComponentAdapterError.unknown }
    }

    func upload(_ data: Data, name: String, parent: DropboxItem, path: String,
                replacing: DropboxItem? = nil) async throws -> DropboxItem {
        if replacing == nil { try await vacant(name,parent:parent) }
        let args = try Self.uploadArgs(parent:parent,name:name,replacing:replacing,data:data)
        guard try await resolve(path) == parent else { throw ComponentAdapterError.conflict }
        let reply = try Self.decode(await send(.dropboxUpload(args,data:data),["2","files","upload"],[:],65536))
        let item = try DropboxItem(reply,scope:scope,parent:parent,tag:"file")
        guard replacing == nil || (item.id == replacing?.id && item.rev != replacing?.rev),
              item.size == data.count, item.hash == Self.contentHash(data) else { throw ComponentAdapterError.unknown }
        try await confirm(item,parent:parent,path:path,name:name)
        guard try await bytes(item) == data else { throw ComponentAdapterError.unknown }
        try await confirm(item,parent:parent,path:path,name:name)
        return item
    }

    /// Dropbox move_v2 has no conditional revision parameter. Recheck just
    /// before dispatch, use the observed ID and fail closed on read-back drift.
    func change(_ input: CJ, operation: String, folder: String) async throws -> (DropboxItem,String) {
        guard let destination = operation == "move" ? input["destination"]?.stringValue : folder
        else { throw ComponentAdapterError.invalid }
        let parent = try await resolve(folder)
        let target = destination == folder ? parent : try await resolve(destination)
        let name = try DropboxItem.leaf(input.field(operation == "move" ? "old" : "name"))
        let path = target.display + "/" + name
        guard path.utf8.count <= 4096 else { throw ComponentAdapterError.limit }
        let route: String, args: CJ, original: DropboxItem?
        switch operation {
        case "mkdir":
            guard input["folderVersion"] == .string(parent.version) else { throw ComponentAdapterError.conflict }
            original = nil
            route = "create_folder_v2"
            args = .object(["path":.string(path),"autorename":.bool(false)])
        case "move","rename":
            let selected = try await select(input,parent:parent)
            guard !selected.locked, try input.field("old").utf8.elementsEqual(selected.name.utf8),
                  !destination.components(separatedBy:"/").contains(selected.id),
                  operation != "move" || (target.id != parent.id && input["destinationVersion"] == .string(target.version))
            else { throw ComponentAdapterError.conflict }
            original = selected
            route = "move_v2"
            args = .object(["from_path":.string(selected.id),"to_path":.string(path),
                            "allow_shared_folder":.bool(false),"autorename":.bool(false),
                            "allow_ownership_transfer":.bool(false)])
        default: throw ComponentAdapterError.denied
        }
        try await vacant(name,parent:target)
        guard try await resolve(destination) == target else { throw ComponentAdapterError.conflict }
        if let original {
            guard try await resolve(folder) == parent,
                  try await item(original.id,in:parent) == original else { throw ComponentAdapterError.conflict }
        }
        let response = try Self.decode(await send(.post(args),["2","files",route],[:],65536))
        guard let metadata = response["metadata"] else { throw ComponentAdapterError.unknown }
        let result = try DropboxItem(metadata,scope:scope,parent:target,tag:operation == "mkdir" ? "folder" : nil)
        if let original {
            guard original.id == result.id, original.rev == result.rev, original.hash == result.hash,
                  original.size == result.size else { throw ComponentAdapterError.unknown }
        }
        try await confirm(result,parent:target,path:destination,name:name)
        return (result,destination)
    }
}
