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
            if !WebDAVEntry.strong(version) { actions.subtract([.read, .move, .rename, .create]) }
            if type == "file" {
                if (try? ComponentFilePin.validate(name)) == nil || (size ?? Int.max) > FileCopyPlan.maximumBytes {
                    actions.remove(.read)
                }
                if !WebDAVPreviewSupport.permits(name:name,size:size,tag:version) { actions.remove(.preview) }
            }
            kind = type
            status = nil
        case .onedrive, .googledrive, .apple, .dropbox:
            let token = try row.field("id")
            guard Self.leaf(token), let stamp = row["version"]?.stringValue, !stamp.isEmpty, stamp.utf8.count <= 1024,
                  ["folder","file","package"].contains(type), row["shortcut"] == nil,
                  row["remoteItem"] == nil else { throw ComponentAdapterError.invalid }
            if provider == .onedrive || provider == .googledrive {
                let google = provider == .googledrive
                guard (google ? GoogleDriveItem.valid(token) : OneDrive.validID(token)),
                      row["path"]?.stringValue?.utf8.elementsEqual((folder.isEmpty ? token : folder + "/" + token).utf8) == true
                else { throw ComponentAdapterError.invalid }
            }
            if provider == .onedrive {
                guard type != "package" else { throw ComponentAdapterError.invalid }
                if !(0...FileCopyPlan.maximumBytes).contains(size ?? -1) { actions.remove(.read) }
                let limit = min(FilePreviewSupport.maximumBytes(for:name) ?? -1, OneDrive.byteLimit)
                if size == nil || (size ?? 0) > limit { actions.remove(.preview) }
            }
            if provider == .dropbox {
                let parents = folder.isEmpty ? [] : folder.components(separatedBy:"/")
                guard parents.count <= 5, parents.allSatisfy(DropboxRoot.validID),
                      Set(parents).count == parents.count, !parents.contains(token),
                      DropboxRoot.validID(token), stamp.wholeMatch(of:/[a-f0-9]{64}/) != nil,
                      row["path"] == .string((parents + [token]).joined(separator:"/")),
                      row["title"] == .string(name), row["type"] == .string(type)
                else { throw ComponentAdapterError.invalid }
                if type == "folder" && parents.count == 5 {
                    actions.subtract([.browse, .create, .mkdir])
                }
            }
            if provider == .googledrive || provider == .dropbox {
                guard type != "package" else { throw ComponentAdapterError.invalid }
                if row["downloadable"] == .bool(true), let size {
                    if size > FileCopyPlan.maximumBytes { actions.remove(.read) }
                    if size > (FilePreviewSupport.maximumBytes(for:name) ?? -1) { actions.remove(.preview) }
                } else {
                    actions.subtract([.read, .preview])
                }
            }
            object = token
            kind = type
            version = stamp
            let knownStates = ["local","cloudOnly","downloading","pendingUpload","synced","conflict","error","unknown"]
            status = row["status"]?.stringValue.map { knownStates.contains($0) ? $0 : "unknown" }
            if provider == .apple {
                var presentation: Set<FileLocationAction> = [.open, .preview, .grapher]
                if kind == "file", let format = DevicePresentationFormat(name:name), let size,
                   size <= format.maximumBytes, let status, ["local","synced","pendingUpload"].contains(status) {
                    presentation.subtract(format.actions)
                }
                actions.subtract(presentation)
                if !(0...FileCopyPlan.maximumBytes).contains(size ?? -1) { actions.remove(.read) }
                if !(0...FileLocationAction.maximumDeviceDownloadBytes).contains(size ?? -1) { actions.remove(.download) }
                switch status {
                case "cloudOnly", "downloading": actions.remove(.read)
                case "local", "synced", "pendingUpload": actions.remove(.download)
                default: actions.subtract([.read,.download])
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
struct FileLocationTickets: Sendable {
    private struct Ticket: Sendable {
        let reference: FileLocationReference
        let device: UUID
        let target: UUID?
        let value: ResolvedLocationItem
        let expires: ContinuousClock.Instant
    }

    private let lifetime: Duration
    private var entries = [String:Ticket]()
    var isEmpty: Bool { entries.isEmpty }

    init(lifetime: Duration = .seconds(120)) { self.lifetime = lifetime }

    mutating func issue(_ items:[ResolvedLocationItem], reference:FileLocationReference,
                        device:UUID, target:UUID? = nil) throws -> [FileLocationItem] {
        expire()
        guard items.count <= 200, entries.count + items.count <= 8192 else { throw ComponentAdapterError.limit }
        let expires = ContinuousClock.now + lifetime
        return items.map { item in
            let key = Host.token()
            entries[key] = Ticket(reference:reference, device:device, target:target, value:item, expires:expires)
            return item.visible(id:key)
        }
    }

    mutating func revoke(_ bindings:Set<UUID>) {
        guard !bindings.isEmpty else { return }
        entries = entries.filter {
            !bindings.contains($0.value.reference.binding) && !bindings.contains($0.value.reference.page)
        }
    }

    mutating func revoke(device: UUID) {
        entries = entries.filter { $0.value.device != device && $0.value.target != device }
    }

    private mutating func expire() {
        entries = entries.filter { $0.value.expires > .now }
    }

    /// Only the ephemeral workspace context owns the tickets. A failed
    /// transaction cannot invalidate a different workspace's selected file.
    static func scheduleExpiry(in store:StateStore<ServerState>) {
        Task { [weak store] in
            while let deadline = await store?.snapshot().context.fileLocationTickets.entries.values.map(\.expires).min() {
                do {
                    try await Task.sleep(until:deadline,clock:.continuous)
                    try await store?.update { $0.context.fileLocationTickets.expire() }
                } catch is CancellationError { return }
                catch {
                    // Expired tickets already fail lookup. Defer cleanup on
                    // transient storage errors instead of spinning.
                    try? await Task.sleep(for:.seconds(30))
                }
            }
        }
    }

    func resolve(_ key:String, reference:FileLocationReference, device:UUID) throws -> ResolvedLocationItem {
        guard key.utf8.count == 64, let ticket = entries[key], ticket.device == device,
              ticket.reference == reference, ticket.expires > .now else { throw ComponentAdapterError.denied }
        return ticket.value
    }
}
