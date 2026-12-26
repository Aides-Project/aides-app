import AidesCore
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// Process-local handles. A restart cannot resurrect a selected object or a
/// partially completed transfer. The caller must also recheck the live grant.
struct HostFileScope: Equatable, Sendable, Encodable {
    var workspace: UUID
    var installation: String
    var package: String
    var area: UUID
    var epoch: UUID?
    var binding: UUID
    var generation: UUID
    var version: Int
    var device: UUID
    var target: UUID
    var resource: String
    var caller: String
}

struct HostFile: Sendable {
    enum Source: Sendable {
        case external(ComponentFilePin)
        case managed(ComponentFilePin, LibraryDocument)
        case staged(FileHandle, String)
    }
    let source: Source
    let name: String
    let size: Int
    let actions: Set<String>
    // Host-only provenance. Never accept this list from a save operation.
    var dependencies: [String] = []
    var original: String?
    var nextcloudDownload: NextcloudDownload?
    var kind: String {
        switch source {
        case .external(let pin): pin.name == nil ? "directory" : "external"
        case .managed: "managed"
        case .staged: "staged"
        }
    }

    var mediaType: String {
        let ext = (name as NSString).pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        return kind == "directory" ? "inode/directory" : mime
    }

    func metadata(_ handle: String, digest: String? = nil) -> CJ {
        var fields: [String:CJ] = ["handle":.string(handle), "name":.string(name), "size":.int(size),
                                   "mediaType":.string(mediaType), "kind":.string(kind)]
        fields["digest"] = digest.map(CJ.string)
        return .object(fields)
    }

    static func stage(_ bytes: Data, name: String) throws -> Self {
        try ComponentFilePin.validate(name)
        guard bytes.count <= 64 << 20 else { throw ComponentAdapterError.limit }
        // tmpfile is private, unlinked immediately, and reclaimed even on crash.
        guard let file = tmpfile() else { throw ComponentAdapterError.failed }
        defer { fclose(file) }
        let fd = fcntl(fileno(file), F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { throw ComponentAdapterError.failed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        } catch { throw ComponentAdapterError.failed }
        return Self(source: .staged(handle, ComponentAdapterHost.digest(bytes)), name: name, size: bytes.count, actions: ["read"])
    }

    func chunk(_ range: Range<Int>) throws -> Data {
        switch source {
        case .external(let pin), .managed(let pin, _):
            do { return try pin.chunk(range) } catch { throw ComponentAdapterError.conflict }
        case .staged(let handle, _):
            var bytes = Data(count: range.count)
            let n = bytes.withUnsafeMutableBytes { pread(handle.fileDescriptor, $0.baseAddress, $0.count, off_t(range.lowerBound)) }
            guard n == range.count else { throw ComponentAdapterError.failed }
            return bytes
        }
    }
}

actor HostFileVault {
    static let shared = HostFileVault()
    private final class Entry: Sendable {
        let scope: HostFileScope
        let file: HostFile
        let expires: ContinuousClock.Instant

        init(scope: HostFileScope, file: HostFile, expires: ContinuousClock.Instant) {
            self.scope = scope
            self.file = file
            self.expires = expires
        }
    }
    private var entries: [String:Entry] = [:]
    private var cleaning = false
    private let ttl: Duration

    init(ttl: Duration = .seconds(600)) { self.ttl = ttl }

    func issue(_ file: HostFile, scope: HostFileScope) throws -> String {
        purge()
        guard entries.count < 8192, file.size >= 0 else { throw ComponentAdapterError.limit }
        if case .staged = file.source {
            let stages = entries.values.filter { $0.file.kind == "staged" }
            guard stages.count < 64, stages.reduce(file.size, { $0 + $1.file.size }) <= 256 << 20 else {
                throw ComponentAdapterError.limit
            }
        }
        let handle = Host.token()
        entries[handle] = Entry(scope: scope, file: file, expires: .now + ttl)
        if !cleaning {
            cleaning = true
            Task { [weak self] in
                while let delay = await self?.nextCleanup() { try? await Task.sleep(for: delay) }
            }
        }
        return handle
    }

    private func nextCleanup() -> Duration? {
        purge()
        guard let first = entries.values.map(\.expires).min() else { cleaning = false; return nil }
        return max(.milliseconds(1), ContinuousClock.now.duration(to: first))
    }

    private func purge() {
        let now = ContinuousClock.now
        entries = entries.filter { $0.value.expires > now }
    }

    func revoke(_ handle: String) { entries[handle] = nil }

    func resolve(_ handle: String, scope: HostFileScope, action: String) throws -> HostFile {
        guard handle.utf8.count == 64, let entry = entries[handle], entry.expires > .now,
              entry.scope == scope, entry.file.actions.contains(action) else { throw ComponentAdapterError.denied }
        return entry.file
    }

    /// The card gets a verifier, not authority to reopen or transfer a file.
    /// A weak reference cannot keep a revoked or purged capability alive.
    func chatCheck(_ handle: String, scope: HostFileScope, action: String,
                   leaf: String?) throws -> @Sendable () throws -> Void {
        let file = try resolve(handle, scope: scope, action: action)
        guard scope.caller == "agent", let entry = entries[handle],
              case .external(let pin) = file.source, pin.name == leaf,
              (leaf == nil) == (action == "create") else { throw ComponentAdapterError.denied }
        return { [weak entry] in
            guard let entry, entry.expires > .now, case .external(let original) = entry.file.source else {
                throw ComponentAdapterError.denied
            }
            try FileSaveDisk.checked { try original.withParent { _ in } }
        }
    }

    typealias Check = @Sendable (HostFile) async throws -> Void

    func stream(_ handle: String, scope: HostFileScope, limit: Int, range: Range<Int>? = nil,
                check: Check, consume: @Sendable (Data) async throws -> Void,
                progress: @Sendable (Int, Int) async throws -> Void = { _,_ in }) async throws -> String {
        let file = try resolve(handle, scope: scope, action: "read")
        let span = range ?? 0..<file.size
        guard span.lowerBound >= 0, span.upperBound <= file.size else { throw ComponentAdapterError.invalid }
        guard span.count <= min(limit, 1 << 30) else { throw ComponentAdapterError.limit }
        var hash = SHA256(), offset = span.lowerBound
        repeat {
            try Task.checkCancellation()
            try await check(file)
            let slice = offset..<min(span.upperBound, offset + (256 << 10))
            let bytes = try resolve(handle, scope: scope, action: "read").chunk(slice)
            hash.update(data: bytes)
            try Task.checkCancellation()
            if !bytes.isEmpty { try await consume(bytes) }
            offset = slice.upperBound
            try await progress(offset - span.lowerBound, span.count)
        } while offset < span.upperBound
        try Task.checkCancellation()
        try await check(file)
        _ = try resolve(handle, scope: scope, action: "read").chunk(offset..<offset)
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        if span == 0..<file.size {
            switch file.source {
            case .managed(_, let doc): guard digest == doc.digest else { throw ComponentAdapterError.conflict }
            case .staged(_, let expected): guard digest == expected else { throw ComponentAdapterError.conflict }
            case .external: break
            }
        }
        return digest
    }
}
