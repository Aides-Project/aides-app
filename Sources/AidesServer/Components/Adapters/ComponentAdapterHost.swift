import AidesCore
import CryptoKit
import Darwin
import Foundation

/// Errors crossing this boundary never include provider bodies, paths, environment or credentials.
enum ComponentAdapterError: Error, Equatable {
    case denied, invalid, unavailable, unknown, limit, failed, conflict
}

/// Constructed by OperationGateway from a live, purpose-bound grant. Never decoded
/// from a manifest or a client. The closures are deliberately fail-closed.
struct ComponentAdapterHost: Sendable {
    var check: @Sendable (ComponentJSON) async throws -> Void = { _ in throw ComponentAdapterError.denied }
    var credential: @Sendable () async throws -> String? = { nil }
    var read: @Sendable (String, ComponentJSON) async throws -> ComponentJSON = { _,_ in throw ComponentAdapterError.denied }
    var storage: @Sendable (ComponentJSON, ComponentJSON) async throws -> ComponentJSON = { _,_ in throw ComponentAdapterError.denied }
    var commandCapture: ComponentCommandCapture?
    var bindingID = UUID()
    var operationID = UUID()
    var directory: URL?
    var resource: ComponentJSON = .object([:])
    var publicResources: ComponentJSON = .object([:])
    var context: ComponentJSON = .object([:])
    var config: ComponentJSON = .object([:])
    var script: String?
    var githubInspection = false
    #if DEBUG
    var testRunnerURL: URL?
    #endif
    var conditional: ConditionalRead?
    var transport: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse) = ComponentNetwork.deliver

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func recheck(_ actual: ComponentJSON) async throws {
        try Task.checkCancellation()
        try await check(actual)
        try Task.checkCancellation()
    }

    func execute(operation: ComponentJSON, input: ComponentJSON) async throws -> ComponentJSON {
        guard let execution = operation["execution"], let adapter = execution["adapter"]?.stringValue,
              input.objectValue != nil, let effects = operation["effects"]?.arrayValue,
              effects.allSatisfy({ $0.stringValue != nil }),
              try JSONEncoder().encode(input).count <= 512 << 10 else { throw ComponentAdapterError.invalid }
        let allowed = Set(effects.compactMap(\.stringValue))
        let actual: ComponentJSON = .object(["execution": execution, "input": input])
        try await recheck(actual)
        let value: ComponentJSON
        switch adapter {
        case "storage":
            guard let action = execution["action"]?.stringValue else { throw ComponentAdapterError.invalid }
            switch action {
            case "list","get","summary","documents": try Self.require(allowed, ["read"])
            case "commit":
                guard allowed.contains("create") || allowed.contains("update") else { throw ComponentAdapterError.denied }
            case "delete": try Self.require(allowed, ["delete"])
            default: throw ComponentAdapterError.invalid
            }
            // The store validates generation, mutation kind and revision inside its own transaction.
            value = try await storage(execution, input)
        case "files":
            try Self.require(allowed, ["read"])
            value = try file(execution)
        case "cli":
            try Self.require(allowed, ["read", "execute"])
            value = try await command(execution, actual: actual)
        case "javascript":
            guard let script, !script.isEmpty, execution["script"]?.stringValue != nil else {
                throw ComponentAdapterError.unavailable
            }
            value = try await javascript(script, execution: execution, input: input)
        case "http", "browser":
            try Self.require(allowed, ["outbound"])
            value = try await remote(execution, input: input, effects: allowed, browser: adapter == "browser")
        case "mcp":
            value = try await mcp(execution, input: input, effects: allowed)
        default: throw ComponentAdapterError.unavailable
        }
        try await recheck(actual)
        guard try JSONEncoder().encode(value).count <= 1 << 20 else { throw ComponentAdapterError.limit }
        return value
    }

    static func require(_ effects: Set<String>, _ expected: Set<String>) throws {
        guard expected.isSubset(of: effects) else { throw ComponentAdapterError.denied }
    }

    static func directoryID(_ root: URL) throws -> String {
        try ChatAttachmentFiles.withDirectory(in: root) { fd in try directoryID(fd) }
    }

    private static func directoryID(_ fd: Int32) throws -> String {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw ComponentAdapterError.conflict }
        return "\(info.st_dev):\(info.st_ino):\(info.st_gen)"
    }

    func withDirectory<T>(_ body: (Int32) throws -> T) throws -> T {
        guard let directory, let id = resource["directoryID"]?.stringValue else { throw ComponentAdapterError.denied }
        do {
            return try ChatAttachmentFiles.withDirectory(in: directory) { fd in
                guard try Self.directoryID(fd) == id else { throw ComponentAdapterError.conflict }
                return try body(fd)
            }
        } catch let error as ComponentAdapterError { throw error }
        catch { throw ComponentAdapterError.denied }
    }

    /// The descriptor stays open between the identity check and openat.
    /// Components cannot turn an input string into a host path.
    private func file(_ execution: ComponentJSON) throws -> ComponentJSON {
        guard execution["action"] == .string("read"), let name = execution["name"]?.stringValue,
              (try? ChatAttachmentFiles.validate(name: name)) != nil else { throw ComponentAdapterError.denied }
        return try withDirectory { root in
            let fd = openat(root, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
            guard fd >= 0 else { throw ComponentAdapterError.denied }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var before = stat(), after = stat()
            guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
                  before.st_nlink == 1, before.st_size <= 512 << 10 else { throw ComponentAdapterError.denied }
            let bytes = try handle.read(upToCount: (512 << 10) + 1) ?? Data()
            guard fstat(fd, &after) == 0, after.st_size == before.st_size, bytes.count == before.st_size,
                  before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  let text = String(data: bytes, encoding: .utf8) else { throw ComponentAdapterError.conflict }
            return .object(["text":.string(text), "digest":.string(Self.digest(bytes))])
        }
    }
}

extension ComponentJSON {
    func adapterStrings(_ field: String) throws -> [String] {
        guard let raw = self[field] else { return [] }
        guard let list = raw.arrayValue, list.count <= 64 else { throw ComponentAdapterError.invalid }
        return try list.map {
            guard let key = $0.stringValue, key.utf8.count <= 256, !key.contains("\0") else { throw ComponentAdapterError.invalid }
            return key
        }
    }
}
