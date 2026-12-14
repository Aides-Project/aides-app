import AidesCore
import Darwin
import Foundation
import Vapor

struct FileIdentity: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let generation: UInt32

    fileprivate init(_ fd: Int32, directory: Bool) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || (info.st_nlink == 1 && info.st_size <= 16_384) else { throw ProjectIO.changed }
        device = info.st_dev
        inode = info.st_ino
        generation = info.st_gen
    }
}

struct ProjectGrant: Codable, Equatable, Sendable {
    let workspace: UUID
    let area: UUID
    let project: UUID
    let grantor: UUID
    let binding: CheckBinding
    let path: String
    let root: FileIdentity
    let script: FileIdentity
    let digest: String
}

enum ProjectIO: Error { case changed, collision, uncertain, missing, unavailable }

/// All leaf operations are relative to a verified, open directory. The bytes
/// sent to the executor are the same snapshot whose digest was approved.
private enum ProjectFiles {
    static func withRoot<T>(_ path: String, _ body: (Int32) throws -> T) throws -> T {
        guard path.hasPrefix("/"), path.utf8.count < 4096, !path.contains("\0"),
              path.split(separator: "/").count >= 2 else { throw ProjectIO.changed }
        return try ChatAttachmentFiles.withDirectory(in: URL(fileURLWithPath: path, isDirectory: true), operation: body)
    }

    static func read(_ name: String, at root: Int32) throws -> (Data, FileIdentity) {
        let fd = openat(root, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw errno == ENOENT ? ProjectIO.missing : ProjectIO.changed }
        defer { close(fd) }
        let before = try FileIdentity(fd, directory: false)
        var buffer = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, data.count + count <= 16_384 else { throw ProjectIO.changed }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard try FileIdentity(fd, directory: false) == before else { throw ProjectIO.changed }
        return (data, before)
    }

    static func script(at root: Int32) throws -> (Data, FileIdentity) {
        let (bytes, identity) = try read("check.sh", at: root)
        guard !bytes.isEmpty, !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else {
            throw ProjectIO.changed
        }
        return (bytes, identity)
    }

    static func bound<T>(_ grant: ProjectGrant, _ body: (Int32, Data) throws -> T) throws -> T {
        try withRoot(grant.path) { directory in
            guard try FileIdentity(directory, directory: true) == grant.root else { throw ProjectIO.changed }
            let (bytes, identity) = try script(at: directory)
            guard identity == grant.script, LocalImport.digest(bytes) == grant.digest else { throw ProjectIO.changed }
            return try body(directory, bytes)
        }
    }
}

extension OperationGateway {
    /// The origin and folder must both be selected on the host. Consume the
    /// local capability once. Remote API clients only ever receive a version.
    func folder(ticket: UUID, project: UUID, device: UUID, state: ServerState) throws -> (ProjectGrant, UUID?) {
        let scope = try policy.page(device, in: state)
        let file = registry.workspace.appending(path: "ProjectChoices").appending(path: ticket.uuidString)
        let choice = try AppJSON.decoder().decode(ProjectFolderChoice.self, from: LocalImport.read(file, limit: 8192))
        guard choice.project == project, choice.device == device,
              (0...120).contains(Date.now.timeIntervalSince(choice.createdAt)),
              state.app.projects.contains(where: { $0.id == project && $0.areaID == choice.area }) else {
            throw Abort(.forbidden)
        }
        try FileManager.default.removeItem(at: file)
        try state.requireArea(choice.area)
        let grant = try observed("project.bind", scope: scope, target: project, key: ticket.uuidString) {
            try ProjectFiles.withRoot(choice.path) { root in
                let (script, identity) = try ProjectFiles.script(at: root)
                return try ProjectGrant(workspace: scope.workspace, area: choice.area, project: project,
                    grantor: device, binding: .init(id: UUID(), platform: choice.platform, canReport: choice.canReport),
                    path: choice.path, root: FileIdentity(root, directory: true), script: identity,
                    digest: LocalImport.digest(script))
            }
        }
        return (grant, choice.previous)
    }
}

/// Only this file can mint a short-lived executor capability. Every launch
/// also rechecks the matching durable dispatch and the live claim.
struct OperationPermit: Sendable {
    fileprivate let owner: AttemptToken
    fileprivate let operation: UUID
    fileprivate let fingerprint: String
    fileprivate let environment: OperationEnvironment
    fileprivate let digest: String
    fileprivate let until: ContinuousClock.Instant

    func check(process: Data, linux: Bool) throws {
        guard ContinuousClock.now < until, environment == (linux ? .linuxVM : .seatbelt),
              LocalImport.digest(process) == digest else { throw ProjectIO.changed }
    }
}
