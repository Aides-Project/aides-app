import AidesCore
import Foundation

enum PhotosFiles {
    static func folder(_ url: URL, access: IWorkAccess) async throws -> IWorkEntry {
        defer { url.stopAccessingSecurityScopedResource() }
        let paths = try await access.protected()
        return try DeviceFileSnapshot.withoutHydration {
            try IWorkEntry(url, folder: true, protected: paths)
        }
    }

    static func read(_ url: URL, access: IWorkAccess, request: AppleServiceRequest) async throws -> PhotosImage {
        defer { url.stopAccessingSecurityScopedResource() }
        try await request.check()
        guard ["jpg", "jpeg", "heic", "tif", "tiff", "png"].contains(url.pathExtension.lowercased())
        else { throw AppleFailure.unsupported }
        let paths = try await access.protected()
        let entry = try DeviceFileSnapshot.withoutHydration {
            try IWorkEntry(url, protected: paths)
        }
        let bytes = try await entry.read(url, expires: request.expires, image: true) {
            try await request.check()
            let paths = try await access.protected()
            _ = try DeviceFileSnapshot.withoutHydration { try entry.verify(url, protected: paths) }
        }
        try await request.check()
        return try PhotosImage(bytes)
    }

    static func save(_ image: PhotosImage, name: String, grant: PhotosGrant, access: IWorkAccess,
                     request: AppleServiceRequest, verify: @Sendable @escaping () async throws -> Void) async throws {
        let call = request.invocation
        guard grant.permits(call), call.operation == "export", name == call.input["name"]?.stringValue,
              call.mutation, call.approver != nil, let folder = grant.folder else { throw AppleFailure.unauthorized }
        try await verify()
        let paths = try await access.protected()
        let url = try DeviceFileSnapshot.withoutHydration { try folder.open(protected: paths) }
        defer { url.stopAccessingSecurityScopedResource() }
        let meta = try DeviceFileSnapshot.withoutHydration { try folder.verify(url, protected: paths) }
        let files = DeviceFileCoordinator(iCloud: folder.cloud, expires: request.expires) {
            try await verify()
            let paths = try await access.protected()
            _ = try DeviceFileSnapshot.withoutHydration { try folder.verify(url, protected: paths) }
        }
        _ = try await files.saveCopy(image.jpeg, to: url, revision: meta.revision, name: name)
    }
}
