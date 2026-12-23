import AidesCore
import Foundation

/// Only FileCopyEndpoint owns this entry point and its approval. The opaque
/// placeholders satisfy the connector schema but resolve to no local files.
extension GoogleDriveService: FileCopyService {
    static func copyFile(_ operation: FileCopyOperation, at location: ResolvedFileLocation,
                         authorize: @Sendable (CJ) async throws -> ServiceSession) async throws -> FileCopyResult {
        guard location.provider == .googledrive else { throw ComponentAdapterError.denied }
        let root = location.resource, folder = location.directory
        var input: [String:CJ] = ["resource":.string(root),"folder":.string(folder)]
        do {
            switch operation {
            case .inspect(let name):
                input["query"] = .string("")
                input["offset"] = .int(0)
                let drive = try GoogleDrive(await authorize(.object(input)))
                guard drive.operation == "browse", drive.root == root, drive.folder == folder
                else { throw ComponentAdapterError.denied }
                let target = try await drive.catalog.vacant(root:root,folder:folder,name:name,version:location.item?.version)
                return .folder(version:target.version)
            case .read:
                guard let item = location.item, item.kind == "file", let size = item.size,
                      (0...FileCopyPlan.maximumBytes).contains(size) else { throw ComponentAdapterError.limit }
                input["folder"] = .string(item.folder)
                input["id"] = .string(item.object)
                input["version"] = .string(item.version)
                input["name"] = .string(item.name)
                input["directory"] = .string(Host.token())
                let drive = try GoogleDrive(await authorize(.object(input)))
                guard drive.operation == "download", drive.root == root, drive.folder == item.folder else {
                    throw ComponentAdapterError.denied
                }
                let selected = try await drive.selection()
                guard selected.size == size, selected.name.utf8.elementsEqual(item.name.utf8) else {
                    throw ComponentAdapterError.conflict
                }
                let data = try await drive.catalog.bytes(selected,limit:FileCopyPlan.maximumBytes)
                _ = try await drive.selection()
                return .content(data)
            case .create(let name,let version,let bytes):
                guard bytes.count <= FileCopyPlan.maximumBytes else { throw ComponentAdapterError.limit }
                let digest = ComponentAdapterHost.digest(bytes)
                input["folderVersion"] = .string(version)
                input["name"] = .string(name)
                input["digest"] = .string(digest)
                input["handle"] = .string(Host.token())
                let drive = try GoogleDrive(await authorize(.object(input)))
                guard drive.operation == "upload", drive.root == root, drive.folder == folder else {
                    throw ComponentAdapterError.denied
                }
                _ = try await drive.create(name:name,version:version,data:bytes)
                return .verified(digest:digest)
            }
        } catch let refusal as DriveRefusal { throw refusal.error }
    }
}
