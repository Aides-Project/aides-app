import AidesCore
import Foundation

extension WebDAVService: FileCopyService {
    static func copyFile(_ operation: FileCopyOperation, at location: ResolvedFileLocation,
                         authorize: @Sendable (CJ) async throws -> ServiceSession) async throws -> FileCopyResult {
        guard location.provider == .webdav, location.resource == "dav" else { throw ComponentAdapterError.denied }
        let route: String
        let fields: [String:CJ]
        let target: WebDAVPath
        switch operation {
        case .read:
            guard let item = location.item, item.kind == "file", item.actions.contains(.read),
                  WebDAVEntry.strong(item.version), let size = item.size,
                  (0...FileCopyPlan.maximumBytes).contains(size) else { throw ComponentAdapterError.denied }
            try ComponentFilePin.validate(item.name)
            target = try WebDAVPath(item.directory)
            route = "download"
            fields = ["path":.string(target.text),"etag":.string(item.version)]
        case .inspect(let name), .create(let name,_,_):
            try ComponentFilePin.validate(name)
            guard location.item == nil || (location.item?.kind == "folder" &&
                  location.item?.actions.contains(.create) == true) else { throw ComponentAdapterError.denied }
            let folder = location.directory
            target = try WebDAVPath(folder.isEmpty ? name : folder + "/" + name)
            if case .inspect = operation {
                route = "browse"
                fields = ["path":.string(folder),"offset":.int(0)]
            } else {
                // The declared upload requires a handle. The placeholder is
                // never issued to the vault and cannot read a local file.
                route = "upload"
                fields = ["path":.string(target.text),"handle":.string(Host.token())]
            }
        }
        let session = try await authorize(.object(fields))
        guard session.route.operation == route, session.route.profile == "webdav",
              session.request.caller == "view", session.request.binding.id == location.binding.id,
              try session.principal().id == location.settings["connection"]?.uuid else {
            throw ComponentAdapterError.denied
        }
        let client = try WebDAVClient(session)
        do {
            let result: FileCopyResult
            switch operation {
            case .read:
                let current = try await client.existing(target)
                guard current.size == location.item?.size else { throw ComponentAdapterError.conflict }
                result = .content(try await client.pinnedBytes(current,maximum:FileCopyPlan.maximumBytes))
            case .inspect:
                result = .folder(version:try await client.copyDestination(location,target:target))
            case .create(_,let version,let bytes):
                guard bytes.count <= FileCopyPlan.maximumBytes else { throw ComponentAdapterError.limit }
                guard try await client.copyDestination(location,target:target) == version else {
                    throw ComponentAdapterError.conflict
                }
                result = try await client.createCopy(bytes)
            }
            try await session.check()
            return result
        } catch {
            if session.possibleMutation { throw ComponentAdapterError.unknown }
            if let failure = error as? WebDAVFailure {
                throw failure.status == "restricted" ? ComponentAdapterError.denied : ComponentAdapterError.unavailable
            }
            throw error
        }
    }
}

private extension WebDAVClient {
    /// Inspect only the selected folder. Some servers retain the same
    /// collection ETag after edits, so seal the complete current level too.
    func copyDestination(_ location: ResolvedFileLocation, target: WebDAVPath) async throws -> String {
        let parent = try WebDAVPath(location.directory,root:true)
        let (folder, children) = try await find(parent,depth:1)
        guard folder.kind == "folder", WebDAVEntry.strong(folder.etag),
              location.item == nil || location.item?.version == folder.etag else {
            throw ComponentAdapterError.conflict
        }
        guard !folder.partial, !children.contains(where:\.partial) else { throw ComponentAdapterError.unavailable }
        guard !children.contains(where:{ $0.path.name.caseInsensitiveCompare(target.name) == .orderedSame })
        else { throw ComponentAdapterError.conflict }
        let snapshot = children.sorted { $0.path.name < $1.path.name }.map {
            [$0.path.name,$0.kind,$0.etag,String($0.size),$0.modified]
        }
        return try TaskBasis.fingerprint([[parent.text,folder.etag]] + snapshot)
    }

    func createCopy(_ bytes: Data) async throws -> FileCopyResult {
        guard session.route.action == "create", session.route.operation == "upload" else {
            throw ComponentAdapterError.denied
        }
        try await vacant(path)
        let response = try await session.send(.put(bytes),path:path.parts,
            headers:["Content-Type":"application/octet-stream","If-None-Match":"*"],limit:65536)
        try response.requireSuccess()
        guard response.status == 201 else { throw ComponentAdapterError.unknown }
        let file = try await find(path,depth:0).selfItem
        guard file.size == bytes.count, response.headers["etag"].map({ $0 == file.etag }) ?? true,
              try await pinnedBytes(file,maximum:FileCopyPlan.maximumBytes) == bytes else {
            throw ComponentAdapterError.unknown
        }
        return .verified(digest:ComponentAdapterHost.digest(bytes))
    }
}
