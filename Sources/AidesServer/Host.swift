import AidesCore
import CryptoKit
import Darwin
import Foundation

struct Host: Sendable {
    let directory: URL
    let modelCacheDirectory: URL
    let bind: String
    let port: Int
    let deviceDescription: DeviceDescription

    static func workspaceDirectory(environment: [String: String]) -> URL {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Aides", directoryHint: .isDirectory)
        return environment["AIDES_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? appSupport
    }

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         deviceDescription: DeviceDescription = .current) throws {
        self.deviceDescription = deviceDescription
        let configuredDirectory = Self.workspaceDirectory(environment: environment)
        try FileManager.default.createDirectory(
            at: configuredDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        directory = configuredDirectory.resolvingSymlinksInPath().standardizedFileURL
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support", directoryHint: .isDirectory)
            .resolvingSymlinksInPath().standardizedFileURL
        let freshRoot = support.appending(path: "Aides Local Workspaces", directoryHint: .isDirectory)
        if let override = environment["AIDES_MODEL_CACHE_DIR"] {
            modelCacheDirectory = URL(fileURLWithPath: override, isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL
        } else if directory.path == support.appending(path: "Aides", directoryHint: .isDirectory).path ||
                    directory.deletingLastPathComponent().path == freshRoot.path {
            modelCacheDirectory = support.appending(path: "Aides Model Cache", directoryHint: .isDirectory)
        } else {
            modelCacheDirectory = directory.deletingLastPathComponent()
                .appending(path: directory.lastPathComponent + ".model-cache", directoryHint: .isDirectory)
        }
        guard modelCacheDirectory.path != directory.path,
              !modelCacheDirectory.path.hasPrefix(directory.path + "/"),
              !directory.path.hasPrefix(modelCacheDirectory.path + "/") else {
            throw StorageError("The model cache must be separate from the workspace.")
        }
        bind = environment["AIDES_HOST"] ?? "127.0.0.1"
        guard ["127.0.0.1", "::1"].contains(bind) else {
            throw StorageError("Aides binds to loopback. Use a private authenticated HTTPS proxy for another Mac.")
        }
        guard let port = Int(environment["AIDES_PORT"] ?? "8317"), (1024...65535).contains(port) else {
            throw StorageError("Invalid server port")
        }
        self.port = port
    }

    private func desktopMarker(_ nonce: String, workspace: UUID, device: UUID) -> URL {
        let binding = workspace.uuidString + "/" + device.uuidString + "/" + nonce
        return directory.appending(path: "invites/desktop-" + Self.digest(binding))
    }

    func createDesktopProof(workspace: UUID, device: UUID) throws -> String {
        let nonce = Self.token()
        let marker = desktopMarker(nonce, workspace: workspace, device: device)
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data().write(to: marker, options: .withoutOverwriting)
        return nonce
    }

    func consumeDesktopProof(_ nonce: String, workspace: UUID, device: UUID, now: Date = .now) -> Bool {
        guard nonce.utf8.count == 64 else { return false }
        let marker = desktopMarker(nonce, workspace: workspace, device: device)
        guard let created = try? marker.resourceValues(forKeys: [.creationDateKey]).creationDate,
              unlink(marker.path) == 0 else { return false }
        return (0..<60).contains(now.timeIntervalSince(created))
    }

    struct Invitation: Codable {
        struct Issuer: Codable {
            let workspace: UUID
            let device: UUID
        }

        let expiresAt: Date
        // Only the local CLI can mint a bootstrap invite without a paired issuer.
        let issuer: Issuer?
    }

    func createInvite(issuer: Invitation.Issuer? = nil) throws -> String {
        let folder = directory.appending(path: "invites", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let now = Date()
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) {
            if let time = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(time) > 600 {
                try? FileManager.default.removeItem(at: file)
            }
        }
        let value = Self.token()
        let invite = Invitation(expiresAt: now.addingTimeInterval(600), issuer: issuer)
        try AppJSON.encoder().encode(invite).write(to: invitation(value), options: .withoutOverwriting)
        return value
    }

    func consumeInvite(_ code: String) -> Invitation? {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard code.count == 64, code.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        let file = invitation(code)
        guard let data = try? Data(contentsOf: file),
              let invite = try? AppJSON.decoder().decode(Invitation.self, from: data) else { return nil }
        do { try FileManager.default.removeItem(at: file) } catch { return nil }
        return invite.expiresAt >= .now ? invite : nil
    }

    func acquireProcessLock() throws -> Int32 {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw StorageError("Cannot open server workspace") }
        defer { close(folder) }
        return try Self.acquireProcessLock(in: folder)
    }

    static func acquireProcessLock(in folder: Int32) throws -> Int32 {
        let descriptor = openat(folder, "server.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw StorageError("Cannot open server lock") }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_uid == getuid(), metadata.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw StorageError("Cannot verify server lock")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw StorageError("An Aides server already owns this data directory")
        }
        return descriptor
    }

    func saveAPIKey(_ key: String, for id: UUID) throws {
        let folder = directory.appending(path: "credentials", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appending(path: id.uuidString)
        try Data(key.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func apiKey(for id: UUID) throws -> String {
        let file = directory.appending(path: "credentials/\(id.uuidString)")
        guard let key = try? String(contentsOf: file, encoding: .utf8), !key.isEmpty else {
            throw StorageError("Model credential is unavailable. Configure the provider on the host.")
        }
        return key
    }

    func deleteAPIKey(for id: UUID) throws {
        let file = directory.appending(path: "credentials/\(id.uuidString)")
        do {
            try FileManager.default.removeItem(at: file)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }

    private func invitation(_ code: String) -> URL {
        directory.appending(path: "invites/\(Self.digest(code))")
    }

    static func digest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func token() -> String {
        (UUID().uuidString + UUID().uuidString).lowercased().replacingOccurrences(of: "-", with: "")
    }
}
