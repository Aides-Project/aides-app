import AidesCore
import Foundation

extension OneDriveService: FileCopyService {
    /// Only the native, one-shot copy gateway can invoke this entry point. A
    /// random, unissued handle fills the legacy View schema. It grants no
    /// access to any local file, and never reaches the upload/download View.
    static func copyFile(_ operation: FileCopyOperation, at location: ResolvedFileLocation,
                         authorize: @Sendable (CJ) async throws -> ServiceSession) async throws -> FileCopyResult {
        guard location.provider == .onedrive, location.location.status == .available else {
            throw ComponentAdapterError.denied
        }
        var fields: [String:CJ] = ["resource":.string(location.resource)]
        let route: String
        switch operation {
        case .inspect(let name):
            route = "browse"
            _ = try OneDrive.leaf(name)
            fields["folder"] = .string(location.directory)
        case .read:
            route = "download"
            guard let item = location.item, item.kind == "file", item.actions.contains(.read),
                  let size = item.size, (0...FileCopyPlan.maximumBytes).contains(size)
            else { throw ComponentAdapterError.denied }
            fields["folder"] = .string(item.folder)
            fields["id"] = .string(item.object)
            fields["version"] = .string(item.version)
            fields["name"] = .string(item.name)
            fields["directory"] = .string(Host.token())
        case .create(let name, let version, let bytes):
            route = "upload"
            guard (1...FileCopyPlan.maximumBytes).contains(bytes.count) else { throw ComponentAdapterError.limit }
            fields["folder"] = .string(location.directory)
            fields["folderVersion"] = .string(version)
            fields["name"] = .string(try OneDrive.leaf(name))
            fields["handle"] = .string(Host.token())
            fields["digest"] = .string(ComponentAdapterHost.digest(bytes))
        }
        let session = try await authorize(.object(fields))
        let drive = try OneDrive(session)
        guard session.request.caller == "view", drive.operation == route,
              session.request.operation["id"] == .string(route), drive.input == .object(fields),
              session.request.binding.id == location.binding.id, session.request.settings == location.settings,
              drive.resource == location.resource else { throw ComponentAdapterError.denied }
        do {
            try await drive.verifySubject()
            let result = try await drive.transfer(operation, item:location.item)
            try await session.check()
            return result
        } catch {
            if session.possibleMutation { throw ComponentAdapterError.unknown }
            if let issue = error as? OneDriveFailure {
                throw issue.status == "restricted" ? ComponentAdapterError.denied : ComponentAdapterError.unavailable
            }
            throw error
        }
    }
}

private extension OneDrive {
    func transfer(_ operation: FileCopyOperation, item: ResolvedLocationItem?) async throws -> FileCopyResult {
        switch operation {
        case .read:
            let entry = try await selected()
            guard let item, !entry.directory, entry.size == item.size,
                  entry.name.utf8.elementsEqual(item.name.utf8) else { throw ComponentAdapterError.conflict }
            let content = try await bytes(entry)
            _ = try await selected()
            return .content(content)
        case .inspect(let name):
            let parent = try await copyFolder(item)
            try await ensureVacant(name,parent)
            return .folder(version:parent.version)
        case .create(let name, let version, let data):
            let parent = try await copyFolder(item)
            guard parent.version == version else { throw ComponentAdapterError.conflict }
            let uploaded = try await createFile(data, name:name, parent:parent, source:.approvedCopy)
            return .verified(digest:uploaded.digest)
        }
    }

    func copyFolder(_ item: ResolvedLocationItem?) async throws -> Item {
        let parent = try await resolve(folder)
        if let item {
            guard item.kind == "folder", item.actions.contains(.create), parent.id == item.object,
                  parent.version == item.version, parent.name.utf8.elementsEqual(item.name.utf8)
            else { throw ComponentAdapterError.conflict }
        } else if parent.id != root { throw ComponentAdapterError.denied }
        return parent
    }
}
