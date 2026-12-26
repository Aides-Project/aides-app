import AidesCore
import Foundation

extension EcoN09 {
    /// Shared Files owns the one-shot copy approval. Unissued placeholders
    /// fill the View schema but cannot grant access to host files.
    static func copyFile(_ operation: FileCopyOperation, at location: ResolvedFileLocation,
                         authorize: @Sendable (CJ) async throws -> ServiceSession) async throws -> FileCopyResult {
        guard location.provider.rawValue == "dropbox", location.location.status == .available
        else { throw ComponentAdapterError.denied }
        var args: [String:CJ] = ["resource":.string(location.resource),"folder":.string(location.directory)]
        let route: String
        switch operation {
        case .inspect(let name):
            _ = try DropboxItem.leaf(name)
            route = "browse"
        case .read:
            guard let item = location.item, item.kind == "file", item.actions.contains(.read),
                  let size = item.size, (0...FileCopyPlan.maximumBytes).contains(size)
            else { throw ComponentAdapterError.denied }
            route = "download"
            args["folder"] = .string(item.folder)
            args["id"] = .string(item.object)
            args["version"] = .string(item.version)
            args["name"] = .string(item.name)
            args["directory"] = .string(Host.token())
        case .create(let name,let version,let bytes):
            guard bytes.count <= FileCopyPlan.maximumBytes else { throw ComponentAdapterError.limit }
            route = "upload"
            args["name"] = .string(try DropboxItem.leaf(name))
            args["folderVersion"] = .string(version)
            args["handle"] = .string(Host.token())
            args["digest"] = .string(ComponentAdapterHost.digest(bytes))
        }
        let session = try await authorize(.object(args))
        let drive = try DropboxDrive(session)
        guard drive.operation == route, session.request.caller == "view",
              session.request.operation["id"] == .string(route), drive.input == .object(args),
              session.request.binding.id == location.binding.id, session.request.settings == location.settings,
              drive.resource == location.resource else { throw ComponentAdapterError.denied }
        do {
            try await drive.api.verify()
            let parent = try await drive.api.resolve(drive.folder)
            let result: FileCopyResult
            switch operation {
            case .read:
                let file = try await drive.api.select(drive.input,parent:parent)
                guard let item = location.item, file.size == item.size, file.name.utf8.elementsEqual(item.name.utf8)
                else { throw ComponentAdapterError.conflict }
                let data = try await drive.api.bytes(file)
                try await drive.api.confirm(file,parent:parent,path:drive.folder,name:file.name)
                result = .content(data)
            case .inspect(let name), .create(let name,_,_):
                if let item = location.item {
                    guard item.kind == "folder", item.actions.contains(.create), parent.id == item.object,
                          parent.version == item.version, parent.name.utf8.elementsEqual(item.name.utf8)
                    else { throw ComponentAdapterError.conflict }
                } else if parent.id != drive.api.root.folder { throw ComponentAdapterError.denied }
                if case let .create(_, version, bytes) = operation {
                    guard version == parent.version else { throw ComponentAdapterError.conflict }
                    _ = try await drive.api.upload(bytes,name:name,parent:parent,path:drive.folder)
                    result = .verified(digest:ComponentAdapterHost.digest(bytes))
                } else {
                    try await drive.api.vacant(name,parent:parent)
                    result = .folder(version:parent.version)
                }
            }
            try await session.check()
            return result
        } catch {
            if session.possibleMutation { throw ComponentAdapterError.unknown }
            throw error
        }
    }
}
