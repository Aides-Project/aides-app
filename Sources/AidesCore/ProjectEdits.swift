import Darwin
import Foundation

/// A separate, explicit user selection. A project check or report permission
/// never grants the assistant permission to edit the project's files.
public enum ProjectEditKind: String, Codable, Sendable, CaseIterable {
    case create, modify, move, delete
}

public struct ProjectEditInput: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let kind: ProjectEditKind
    public let name: String
    public let destination: String?
    public let text: String?
    public let model: Bool

    public init(id: UUID = UUID(), kind: ProjectEditKind, name: String, destination: String? = nil,
                text: String? = nil, model: Bool = false) {
        self.id = id
        self.kind = kind
        self.name = name
        self.destination = destination
        self.text = text
        self.model = model
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let keys = Set(fields.allKeys.map(\.stringValue))
        try EditKey.check(decoder, keys)
        id = try fields.decode(UUID.self, forKey: .id)
        kind = try fields.decode(ProjectEditKind.self, forKey: .kind)
        name = try fields.decode(String.self, forKey: .name)
        destination = try fields.decodeIfPresent(String.self, forKey: .destination)
        text = try fields.decodeIfPresent(String.self, forKey: .text)
        model = try fields.decode(Bool.self, forKey: .model)
    }
}

public struct ProjectEditChoice: Codable, Equatable, Sendable {
    public let run: UUID
    public let binding: UUID
    public let device: UUID
    public let folder: URL
    public let items: [ProjectEditInput]

    public init(run: UUID, binding: UUID, device: UUID, folder: URL, items: [ProjectEditInput]) {
        self.run = run
        self.binding = binding
        self.device = device
        self.folder = folder
        self.items = items
    }

    package static let fileLimit = 64 << 10
    package static let totalLimit = 256 << 10
    package static let ticketLimit = 2 << 20
    package static let lifetime: TimeInterval = 120
    package static let directory = "Projects/.aides-edit-choices"

    package func validate() throws {
        try Self.validate(items)
    }

    package static func validate(_ items: [ProjectEditInput]) throws {
        guard (1...16).contains(items.count), Set(items.map(\.id)).count == items.count else {
            throw ChatAttachmentFileError.invalidPath
        }
        var names = Set<String>(), count = 0
        for item in items {
            for name in [item.name, item.destination].compactMap({ $0 }) {
                try ComponentFilePin.validate(name)
                let key = name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                guard key != "check.sh", names.insert(key).inserted else { throw ChatAttachmentFileError.invalidPath }
            }
            let writes = item.kind == .create || item.kind == .modify
            guard (item.kind == .move) == (item.destination != nil),
                  writes ? (item.model != (item.text != nil)) : (item.text == nil && !item.model)
            else { throw ChatAttachmentFileError.invalidPath }
            if let target = item.destination {
                guard (target as NSString).pathExtension.lowercased() == (item.name as NSString).pathExtension.lowercased()
                else { throw ChatAttachmentFileError.invalidPath }
            }
            if let text = item.text {
                count += text.utf8.count
                guard !text.utf8.contains(0), text.utf8.count <= Self.fileLimit, count <= Self.totalLimit
                else { throw ChatAttachmentFileError.tooLarge }
            }
        }
    }

    /// Never send these paths, pins or proposed bytes in a chat message.
    package struct Selection: Codable, Sendable {
        package let choice: ProjectEditChoice
        package let root: ComponentFilePin
        package let pins: [UUID: ComponentFilePin]
        package let issued: Date
    }

    /// The private handoff folder cannot be opened through attachment,
    /// indexing or component APIs. Only descend from the verified host root.
    package static func withTickets<T>(in workspace: URL, create: Bool = false,
                                       _ body: (Int32) throws -> T) throws -> T {
        try ChatAttachmentFiles.withDirectory(in: workspace) { root in
            var parent = fcntl(root, F_DUPFD_CLOEXEC, 0)
            guard parent >= 0 else { throw ChatAttachmentFileError.io }
            defer { close(parent) }
            var rootInfo = stat()
            guard fstat(root, &rootInfo) == 0, rootInfo.st_uid == geteuid(), rootInfo.st_mode & 0o022 == 0
            else { throw ChatAttachmentFileError.invalidPath }
            for name in directory.components(separatedBy: "/") {
                if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw ChatAttachmentFileError.io }
                let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw ChatAttachmentFileError.invalidPath }
                close(parent)
                parent = child
                var info = stat()
                guard fstat(parent, &info) == 0, info.st_dev == rootInfo.st_dev,
                      info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
                    throw ChatAttachmentFileError.invalidPath
                }
            }
            return try body(parent)
        }
    }

    package static func prune(in workspace: URL) throws {
        try withTickets(in: workspace, prune)
    }

    private static func prune(_ fd: Int32) throws {
        let copy = openat(fd, ".", O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard copy >= 0 else { throw ChatAttachmentFileError.io }
        guard let stream = fdopendir(copy) else { close(copy); throw ChatAttachmentFileError.io }
        defer { closedir(stream) }
        while let item = readdir(stream) {
            let length = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: item.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            guard UUID(uuidString: name)?.uuidString == name else { continue }
            var file = stat()
            if fstatat(fd, name, &file, AT_SYMLINK_NOFOLLOW) == 0, file.st_mode & S_IFMT == S_IFREG,
               file.st_uid == geteuid(), file.st_nlink == 1, file.st_mode & 0o077 == 0,
               Date.now.timeIntervalSince1970 - Double(file.st_mtimespec.tv_sec) > Self.lifetime {
                _ = unlinkat(fd, name, 0)
            }
        }
    }

    public func stage(in workspace: URL) throws -> UUID {
        try validate()
        let root = try ComponentFilePin.choose(folder, directory: true)
        var pins = [UUID: ComponentFilePin]()
        try root.withParent { fd in
            for input in items where input.kind != .create {
                // Unreadable entries can only appear as disabled rows.
                pins[input.id] = try? root.child(input.name, at: fd)
            }
        }
        let selection = Selection(choice: self, root: root, pins: pins, issued: .now)
        let data = try AppJSON.encoder().encode(selection)
        guard data.count <= Self.ticketLimit else { throw ChatAttachmentFileError.tooLarge }
        let id = UUID()
        try Self.withTickets(in: workspace, create: true) { fd in
            try Self.prune(fd)
            let file = openat(fd, id.uuidString, O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL | O_WRONLY, 0o600)
            guard file >= 0 else { throw ChatAttachmentFileError.io }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: data)
                try handle.close()
            } catch {
                _ = unlinkat(fd, id.uuidString, 0)
                throw error
            }
        }
        return id
    }
}

/// Only the requester can exchange these short-lived, target-selected
/// references. IDs used for review rows are independent of the tickets.
package struct ProjectEditSubmission: Codable, Equatable, Sendable {
    package let binding: UUID
    package let target: UUID
    package let items: [ProjectEditInput]
    package let tickets: [UUID]

    package init(binding: UUID, target: UUID, items: [ProjectEditInput], tickets: [UUID]) throws {
        self.binding = binding
        self.target = target
        self.items = items
        self.tickets = tickets
        try validate()
    }

    package init(from decoder: Decoder) throws {
        try EditKey.check(decoder, ["binding", "target", "items", "tickets"])
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(binding: fields.decode(UUID.self, forKey: .binding),
                      target: fields.decode(UUID.self, forKey: .target),
                      items: fields.decode([ProjectEditInput].self, forKey: .items),
                      tickets: fields.decode([UUID].self, forKey: .tickets))
    }

    private func validate() throws {
        try ProjectEditChoice.validate(items)
        guard items.count == tickets.count, Set(items.map(\.id)).isDisjoint(with: tickets) else {
            throw ChatAttachmentFileError.invalidPath
        }
    }
}

private struct EditKey: CodingKey {
    let stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { nil }
    init?(intValue: Int) { return nil }

    static func check(_ decoder: Decoder, _ expected: Set<String>) throws {
        let fields = try decoder.container(keyedBy: Self.self)
        guard Set(fields.allKeys.map(\.stringValue)) == expected else {
            throw StorageError("Unexpected project edit parameters.")
        }
    }
}

public struct ProjectEditRequest: Codable, Equatable, Sendable {
    public let ticket: UUID
    public init(ticket: UUID) { self.ticket = ticket }

    public init(from decoder: Decoder) throws {
        try EditKey.check(decoder, ["ticket"])
        ticket = try decoder.container(keyedBy: CodingKeys.self).decode(UUID.self, forKey: .ticket)
    }
}

public enum ProjectEditStatus: String, Codable, Sendable {
    case pending, denied, dispatched, verified, conflict, failed, unknown, skipped, unavailable
}

public struct ProjectEditItem: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let kind: ProjectEditKind
    public let name: String
    public let destination: String?
    public let before: String?
    public let after: String?
    public let beforeDigest: String?
    public let afterDigest: String?
    public let beforeBytes: Int
    public let afterBytes: Int
    public package(set) var status: ProjectEditStatus
    public package(set) var reason: String?
    /// Nil for a regular file. A directory operation has no file bytes.
    package let directoryPaths: [String]?

    package init(id: UUID, kind: ProjectEditKind, name: String, destination: String?, before: String?, after: String?,
                 beforeDigest: String?, afterDigest: String?, beforeBytes: Int, afterBytes: Int,
                 status: ProjectEditStatus, reason: String? = nil, directoryPaths: [String]? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.destination = destination
        self.before = before
        self.after = after
        self.beforeDigest = beforeDigest
        self.afterDigest = afterDigest
        self.beforeBytes = beforeBytes
        self.afterBytes = afterBytes
        self.status = status
        self.reason = reason
        self.directoryPaths = directoryPaths
    }
}

/// Available only through an authenticated, explicit review request. Never
/// stored as a MessageBlock, unsanitized task event or provider context.
public struct ProjectEditPlan: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let run: UUID
    public let project: UUID
    public let device: UUID
    public let undoOf: UUID?
    public let expires: Date
    public let recoveryExpires: Date
    public package(set) var sequence: Int
    public package(set) var fingerprint: String
    public package(set) var items: [ProjectEditItem]

    package init(id: UUID, run: UUID, project: UUID, device: UUID, undoOf: UUID?, expires: Date,
                 recoveryExpires: Date, sequence: Int, fingerprint: String, items: [ProjectEditItem]) {
        self.id = id
        self.run = run
        self.project = project
        self.device = device
        self.undoOf = undoOf
        self.expires = expires
        self.recoveryExpires = recoveryExpires
        self.sequence = sequence
        self.fingerprint = fingerprint
        self.items = items
    }
}

public struct ProjectEditDecision: Codable, Equatable, Sendable {
    public let id: UUID
    public let fingerprint: String
    public let sequence: Int
    public let selected: [UUID]

    public init(id: UUID, fingerprint: String, sequence: Int, selected: [UUID]) {
        self.id = id
        self.fingerprint = fingerprint
        self.sequence = sequence
        self.selected = selected
    }

    public init(from decoder: Decoder) throws {
        try EditKey.check(decoder, ["id", "fingerprint", "sequence", "selected"])
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        fingerprint = try fields.decode(String.self, forKey: .fingerprint)
        sequence = try fields.decode(Int.self, forKey: .sequence)
        selected = try fields.decode([UUID].self, forKey: .selected)
        guard selected.count <= 16, Set(selected).count == selected.count, fingerprint.utf8.count == 64,
              sequence == 1 else { throw StorageError("Invalid project edit decision.") }
    }
}

public struct ProjectEditHistory: Codable, Equatable, Sendable {
    public let plans: [ProjectEditPlan]
    public package(set) var continuations: [ProjectEditContinuation]? = nil
    public init(plans: [ProjectEditPlan]) { self.plans = plans }
}
