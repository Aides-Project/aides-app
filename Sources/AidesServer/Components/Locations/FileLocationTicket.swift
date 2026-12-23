import AidesCore
import Foundation

/// Never parse a user-supplied path, provider ID, ETag or handle. Each item
/// descends from an actual page in a single, freshly resolved directory.
struct ResolvedLocationItem: Equatable, Sendable {
    let object, folder, version, name, kind: String
    let size: Int?
    let status, issue: String?
    let actions: Set<FileLocationAction>

    var directory: String { folder.isEmpty ? object : folder + "/" + object }

    static func leaf(_ value: String) -> Bool {
        (1...255).contains(value.utf8.count) && value != "." && value != ".." &&
            value.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\").union(.controlCharacters)) == nil &&
            !value.unicodeScalars.contains { $0.properties.isBidiControl }
    }

    init(row: CJ, provider: FileLocationProvider, folder: String, allowed: Set<FileLocationAction>) throws {
        guard let title = (row["name"] ?? row["title"])?.stringValue, Self.leaf(title),
              let type = (row["kind"] ?? row["type"])?.stringValue, folder.utf8.count <= 4096,
              folder.isEmpty || folder.split(separator: "/").count < 64 else { throw ComponentAdapterError.invalid }
        name = title
        size = row["size"]?.intValue.flatMap { $0 < 0 ? nil : $0 }
        self.folder = folder
        let knownIssues = ["signIn","iCloudUnavailable","noSpace","permission","offline","retry","download","refresh"]
        issue = row["issue"]?.stringValue.flatMap { knownIssues.contains($0) ? $0 : nil }
        var actions = allowed
        switch provider {
        case .host:
            guard folder.isEmpty, ["managed","external"].contains(type),
                  let handle = row["handle"]?.stringValue, handle.utf8.count == 64 else {
                throw ComponentAdapterError.invalid
            }
            object = handle
            version = try TaskBasis.fingerprint([handle])
            kind = "file"
            status = nil
        case .webdav:
            let path = try WebDAVPath(row.field("path"))
            guard path.text.utf8.elementsEqual((folder.isEmpty ? name : folder + "/" + name).utf8),
                  ["file","folder"].contains(type), row["code"] == .int(200) else { throw ComponentAdapterError.invalid }
            object = name
            version = row["etag"]?.stringValue ?? ""
            if !WebDAVEntry.strong(version) { actions.subtract([.read, .move, .rename, .preview]) }
            kind = type
            status = nil
        case .onedrive, .googledrive, .apple:
            let token = try row.field("id")
            guard Self.leaf(token), let stamp = row["version"]?.stringValue, !stamp.isEmpty, stamp.utf8.count <= 1024,
                  ["folder","file","package"].contains(type), row["shortcut"] == nil,
                  row["remoteItem"] == nil else { throw ComponentAdapterError.invalid }
            if provider == .onedrive {
                guard OneDrive.validID(token),
                      row["path"]?.stringValue?.utf8.elementsEqual((folder.isEmpty ? token : folder + "/" + token).utf8) == true
                else { throw ComponentAdapterError.invalid }
            }
            object = token
            kind = type
            version = stamp
            let knownStates = ["local","cloudOnly","downloading","pendingUpload","synced","conflict","error","unknown"]
            status = row["status"]?.stringValue.map { knownStates.contains($0) ? $0 : "unknown" }
            if provider == .apple {
                switch status {
                case "cloudOnly", "downloading": actions.subtract([.read,.preview,.open])
                case "local", "synced", "pendingUpload": actions.remove(.download)
                default: actions.subtract([.read,.download,.preview,.open])
                }
            }
        }
        if kind == "folder" {
            actions.formIntersection([.browse, .details, .mkdir, .reveal, .create])
        } else {
            actions.subtract([.browse, .create, .mkdir])
            if kind == "package" { actions.subtract([.read, .select]) }
        }
        self.actions = actions
    }

    func visible(id: String) -> FileLocationItem {
        FileLocationItem(id: id, name: name, kind: kind, version: version, size: size, status: status, actions: actions, issue: issue)
    }
}

/// Process-only continuation tickets. A restart, grant edit, device change or
/// workspace switch requires another listing. No disk cache of object metadata.
actor FileLocationTickets {
    static let shared = FileLocationTickets()
    private struct Ticket {
        let reference: FileLocationReference
        let device: UUID
        let value: ResolvedLocationItem
        let expires: ContinuousClock.Instant
    }

    private let lifetime: Duration
    private var entries = [String:Ticket]()
    private var reaping = false

    init(lifetime: Duration = .seconds(120)) { self.lifetime = lifetime }

    func issue(_ items: [ResolvedLocationItem], reference: FileLocationReference, device: UUID) throws -> [FileLocationItem] {
        purge()
        guard items.count <= 200, entries.count + items.count <= 8192 else { throw ComponentAdapterError.limit }
        let expires = ContinuousClock.now + lifetime
        let result = items.map { item in
            let key = Host.token()
            entries[key] = Ticket(reference: reference, device: device, value: item, expires: expires)
            return item.visible(id: key)
        }
        if !reaping && !items.isEmpty {
            reaping = true
            Task { [weak self] in
                while let delay = await self?.purge() { try? await Task.sleep(for: delay) }
            }
        }
        return result
    }

    @discardableResult private func purge() -> Duration? {
        entries = entries.filter { $0.value.expires > .now }
        guard let deadline = entries.values.map(\.expires).min() else { reaping = false; return nil }
        return max(.milliseconds(1), ContinuousClock.now.duration(to: deadline))
    }

    func resolve(_ key: String, reference: FileLocationReference, device: UUID) throws -> ResolvedLocationItem {
        guard key.utf8.count == 64, let ticket = entries[key], ticket.device == device,
              ticket.reference == reference, ticket.expires > .now else { throw ComponentAdapterError.denied }
        return ticket.value
    }
}
