import CryptoKit
import Foundation

/// Release policy for authenticated registry entries and pinned installations.
/// A manifest name (even the same short ID) is not a repository identity.
package enum ComponentRetirement {
    package static func applies(ownerID: Int?, repositoryID: Int?) -> Bool {
        // Aides-Project/comp-terminal. Existing grants never become shell access.
        ownerID == 368857922 && repositoryID == 1499018457
    }
}

extension ComponentJSON {
    package var isRetiredRepository: Bool {
        ComponentRetirement.applies(ownerID: self["ownerID"]?.intValue, repositoryID: self["repositoryID"]?.intValue)
    }
}

public enum EntryKind: String, Codable, Sendable { case connector, skill, view, widget }

public struct ComponentEntry: Codable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let entry: String
    public let description: String?
    public let optionalRequires: [String]?
    public let requires: [String]?
    public let aliases: [String]?
    public let examples: [String]?
    public var searchable: String { ([name, description ?? ""] + (aliases ?? []) + (examples ?? [])).joined(separator: " ") }
}

public struct ComponentManifest: Codable, Identifiable, Sendable {
    public let schemaVersion: Int
    public let id: String
    public let name: String
    public let version: String
    public let minAidesVersion: String?
    public let description: String?
    public let icon: String?
    public let configuration: ComponentJSON?
    public let connectors: [ComponentEntry]?
    public let skills: [ComponentEntry]?
    public let views: [ComponentEntry]?
    public let widgets: [ComponentEntry]?
    public var entries: [(EntryKind, ComponentEntry)] {
        var all: [(EntryKind, ComponentEntry)] = []
        for (kind, entries) in [(EntryKind.connector, connectors), (.skill, skills), (.view, views), (.widget, widgets)] {
            for entry in entries ?? [] { all.append((kind, entry)) }
        }
        return all
    }
}

public struct ComponentBinding: Codable, Identifiable, Sendable {
    public let id: UUID
    public let area: UUID
    public var component: String
    public let kind: EntryKind
    public let entry: String
    public var enabled = true
    public var manual = false
    public var eligible = false
    public var version = 0
    // The host always replaces this on save, even for a reused client ID.
    package var generation: UUID?
    public var projects: [UUID] = []
    public init(area: UUID, component: String, kind: EntryKind, entry: String) {
        id = UUID()
        self.area = area
        self.component = component
        self.kind = kind
        self.entry = entry
    }
}

public struct LibraryDocument: Codable, Identifiable, Sendable {
    public let id: UUID
    public var binding: UUID
    public let name: String
    public let digest: String
    package var generation: UUID? = UUID()
    public let version: Int
    public init(id: UUID = UUID(), binding: UUID, name: String, digest: String, version: Int) {
        self.id = id
        self.binding = binding
        self.name = name
        self.digest = digest
        self.version = version
    }
}

public struct ComponentCatalog: Codable, Sendable {
    public let revision: Int
    public let packages: [ComponentManifest]
    public let bindings: [ComponentBinding]
    public let documents: [LibraryDocument]
    public let invalid: [String]
    public init(revision: Int, packages: [ComponentManifest], bindings: [ComponentBinding],
                documents: [LibraryDocument], invalid: [String]) {
        self.revision = revision
        self.packages = packages
        self.bindings = bindings
        self.documents = documents
        self.invalid = invalid
    }
}

public enum ComponentChange: Codable, Sendable {
    case install(UUID), uninstall(String, [UUID]), bind(ComponentBinding), remove(UUID)
    case importFiles(UUID, UUID), deleteDocument(UUID)
    case importCopies(UUID, UUID), deleteCopy(UUID,UUID,Int)
}

public struct ComponentEdit: Codable, Sendable {
    public let revision: Int
    public let change: ComponentChange
    public init(_ revision: Int, _ change: ComponentChange) {
        self.revision = revision
        self.change = change
    }
}

/// Local handoff. The network protocol accepts only an opaque UUID, never a host path.
public struct LocalImport: Codable, Sendable {
    public let source: String
    public let files: [String: Data]
    public let skipped: Int
    public var bytes: Int { files.values.reduce(0) { $0 + $1.count } }

    package init(source: String, files: [String: Data]) {
        self.source = source
        self.files = files
        skipped = 0
    }

    public init(at folder: URL, documents: Bool = false) throws {
        source = Self.digest(Data(folder.standardizedFileURL.path.utf8))
        var collected: [String: Data] = [:]
        var excluded = 0
        var size = 0
        var scanned = 0
        func visit(_ root: URL, prefix: String, depth: Int) throws {
            guard depth <= 6 else { throw StorageError("Folder nesting limit exceeded.") }
            let names = try ChatAttachmentFiles.list(in: root)
            let raw = try FileManager.default.contentsOfDirectory(atPath: root.path)
            // An empty second root does not survive conversion to a file map.
            if !documents, depth == 0, raw.contains("connector"), raw.contains("connectors") {
                throw StorageError("path: connector/ and connectors/ cannot coexist")
            }
            let omitted = raw.filter { !names.contains($0) && !names.contains($0 + "/") && $0 != ".DS_Store" }
            if !documents && !omitted.isEmpty { throw StorageError("Unsafe component entry.") }
            excluded += omitted.count
            scanned += raw.count
            guard scanned <= 500 else { throw StorageError("Select a smaller folder.") }
            for name in names where name != ".DS_Store" {
                if name.hasSuffix("/") {
                    if documents { excluded += 1; continue }
                    try visit(root.appending(path: name), prefix: prefix + name, depth: depth + 1)
                    continue
                }
                let ext = (name as NSString).pathExtension.lowercased()
                if documents && !Self.formats.contains(ext) { excluded += 1; continue }
                guard documents || ["md", "json", "txt", "png", "js"].contains(ext) else { throw StorageError("Unsupported package file.") }
                let limit = documents ? 2_097_152 : 524_288
                guard let data = try? ChatAttachmentFiles.read(name, in: root, maximumBytes: limit) else {
                    if documents { excluded += 1; continue }
                    throw StorageError("Unreadable component entry.")
                }
                size += data.count
                guard size <= (documents ? 12_582_912 : 4_194_304) else { throw StorageError("Select a smaller folder.") }
                collected[prefix + name] = data
            }
        }
        try visit(folder, prefix: "", depth: 0)
        guard !collected.isEmpty else { throw StorageError("No supported files found.") }
        if !documents { _ = try ComponentMessages.preflight(collected) }
        files = collected
        skipped = excluded
    }

    public static let formats = ["pdf","md","txt","swift","py","js","ts","json","csv","c","cpp","h","rs","go"]
    private static let hex = Array("0123456789abcdef".utf8)

    public static func digest(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var bytes = [UInt8]()
        bytes.reserveCapacity(2 * SHA256.Digest.byteCount)
        digest.withUnsafeBytes { buffer in
            for byte in buffer {
                bytes.append(hex[Int(byte >> 4)])
                bytes.append(hex[Int(byte & 15)])
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public func stage(in workspace: URL, id: UUID) throws {
        let root = workspace.appending(path: "Context")
        try Self.makeDirectory(root)
        try JSONEncoder().encode(self).write(to: root.appending(path: id.uuidString + ".json"), options: .withoutOverwriting)
    }

    public static func makeDirectory(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try ChatAttachmentFiles.list(in: root)
    }

    public static func read(_ url: URL, limit: Int) throws -> Data {
        try ChatAttachmentFiles.read(url.lastPathComponent, in: url.deletingLastPathComponent(), maximumBytes: limit)
    }
}
