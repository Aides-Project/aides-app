import AidesCore
import Foundation
import Security

struct AppleFileDevice: Codable, Sendable, Equatable {
    let workspace: UUID
    let target: UUID

    var key: String { "aides.deviceRoots.\(workspace.uuidString).\(target.uuidString)" }
}

struct AppleFileGrant: Codable, Sendable, Hashable {
    let binding: UUID
    let generation: UUID
    let resource: UUID
    let profile: String
}

struct AppleFileGrantList: Decodable, Sendable {
    let workspaceID: UUID
    let grants: [AppleFileGrant]
}

protocol AppleBookmarkRecord: Codable, Sendable {
    var device: AppleFileDevice { get }
    var grant: AppleFileGrant { get }
    func permits(_ invocation: AppleInvocation) -> Bool
}

/// This record never leaves the executing desktop's local keychain.
struct AppleFileBookmark: AppleBookmarkRecord {
    let grant: AppleFileGrant
    let device: AppleFileDevice
    let area: UUID
    let project: UUID?
    let installation: UUID
    let component: String
    let actions: Set<String>
    let identity: AppleFileIdentity
    let location: AppleFileLocation
    let scoped: Bool
    private let bookmark: Data
    private let path: String

    init(selection url: URL, synced: Bool, request: AppleSourceRequest, protected: [String]) throws {
        let source = request.invocation
        guard source.authorization, source.operation == "selectSource", !source.mutation,
              source.resource.isEmpty, source.profile == "apple.files", !request.actions.isEmpty else {
            throw AppleFailure.unauthorized
        }
        let chain = try AppleFileChain(root: url, protected: protected)
        grant = AppleFileGrant(binding: source.binding, generation: source.generation,
                               resource: UUID(), profile: source.profile)
        device = AppleFileDevice(workspace: source.workspace, target: source.target)
        area = source.area
        project = source.project
        installation = source.installation
        component = source.component
        actions = Set(request.actions)
        identity = chain.identity
        location = .classify(ubiquitous: identity.ubiquitous, mounted: identity.mounted, syncFolder: synced)
        path = url.path
        guard let task = SecTaskCreateFromSelf(nil) else { throw AppleFailure.unavailable }
        scoped = SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
        // A sandboxed build must be able to make an app-scoped bookmark.
        // Never downgrade it to an unscoped grant if creation fails.
        var options = URL.BookmarkCreationOptions()
        if scoped {
            options.insert(.withSecurityScope)
            if !actions.contains("create") { options.insert(.securityScopeAllowOnlyReadAccess) }
        }
        bookmark = try url.bookmarkData(options: options)
        try chain.validate(protected: protected)
    }

    func permits(_ invocation: AppleInvocation) -> Bool {
        !invocation.authorization && grant.profile == invocation.profile &&
        grant.resource.uuidString == invocation.resource && grant.binding == invocation.binding &&
        grant.generation == invocation.generation && device.workspace == invocation.workspace &&
        device.target == invocation.target && area == invocation.area &&
        (project == nil || project == invocation.project) &&
        installation == invocation.installation && component == invocation.component &&
        actions.contains(invocation.operation) && invocation.caller == "view"
    }

    /// Caller owns the matching stop on success. A move, replacement, or stale
    /// bookmark requires a new user selection, never an automatic re-bind.
    func open(protected: [String]) throws -> AppleFileChain {
        var stale = false
        var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        if scoped { options.insert(.withSecurityScope) }
        let url = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil,
                          bookmarkDataIsStale: &stale)
        let access = !scoped || url.startAccessingSecurityScopedResource()
        do {
            guard access, !stale, url.path == path else { throw AppleFailure.revoked }
            let chain = try AppleFileChain(root: url, protected: protected)
            guard chain.identity == identity else { throw AppleFailure.revoked }
            return chain
        } catch {
            if access { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }
}

/// The local index contains only random handles, binding generation and expiry
/// for pending choices. There are no names, URLs or bookmarks in defaults.
actor AppleFileVault {
    static let profiles = ["apple.files", "apple.pages", "apple.numbers", "apple.keynote", "apple.photos"]

    struct Item: Codable, Sendable {
        let grant: AppleFileGrant
        let pendingUntil: Date?
    }

    private let read: @Sendable (String) throws -> Data?
    private let save: @Sendable (Data, String) throws -> Void
    private let remove: @Sendable (String) throws -> Void
    private let readIndex: @Sendable (String) -> Data?
    private let writeIndex: @Sendable (Data?, String) -> Void

    init(readIndex: @escaping @Sendable (String) -> Data? = { UserDefaults.standard.data(forKey: $0) },
         writeIndex: @escaping @Sendable (Data?, String) -> Void = { UserDefaults.standard.set($0, forKey: $1) },
         read: @escaping @Sendable (String) throws -> Data?,
         save: @escaping @Sendable (Data, String) throws -> Void,
         remove: @escaping @Sendable (String) throws -> Void) {
        self.readIndex = readIndex
        self.writeIndex = writeIndex
        self.read = read
        self.save = save
        self.remove = remove
    }

    func index(_ device: AppleFileDevice) throws -> [Item] {
        guard let data = readIndex(device.key) else { return [] }
        return try JSONDecoder().decode([Item].self, from: data)
    }

    private func set(_ values: [Item], _ device: AppleFileDevice) throws {
        writeIndex(values.isEmpty ? nil : try JSONEncoder().encode(values), device.key)
    }

    func insert(_ record: some AppleBookmarkRecord, expires: Date) throws {
        var values = try index(record.device)
        guard values.count < 512 else { throw AppleFailure.tooLarge }
        let account = record.device.key + "." + record.grant.resource.uuidString
        values.append(Item(grant: record.grant, pendingUntil: expires.addingTimeInterval(120)))
        try set(values, record.device)
        do { try save(JSONEncoder().encode(record), account) }
        catch {
            try set(Array(values.dropLast()), record.device)
            throw error
        }
    }

    func load(_ invocation: AppleInvocation) throws -> AppleFileBookmark {
        guard invocation.profile == "apple.files" else { throw AppleFailure.revoked }
        return try load(invocation, as: AppleFileBookmark.self)
    }

    func load<T: AppleBookmarkRecord>(_ invocation: AppleInvocation, as type: T.Type) throws -> T {
        let device = AppleFileDevice(workspace: invocation.workspace, target: invocation.target)
        guard let item = try index(device).first(where: { $0.grant.resource.uuidString == invocation.resource && $0.grant.profile == invocation.profile }),
              let data = try read(device.key + "." + item.grant.resource.uuidString) else {
            throw AppleFailure.revoked
        }
        let record = try JSONDecoder().decode(type, from: data)
        guard record.grant == item.grant, record.permits(invocation) else { throw AppleFailure.revoked }
        return record
    }

    func discard(_ grant: AppleFileGrant, device: AppleFileDevice) throws {
        let values = try index(device)
        guard values.contains(where: { $0.grant == grant }) else { return }
        try remove(device.key + "." + grant.resource.uuidString)
        try set(values.filter { $0.grant != grant }, device)
    }

    func reconcile(_ reply: AppleFileGrantList, device: AppleFileDevice, snapshot: [Item], now: Date = .now) throws {
        guard reply.workspaceID == device.workspace, reply.grants.allSatisfy({ Self.profiles.contains($0.profile) }) else {
            throw AppleFailure.invalid
        }
        let known = Set(reply.grants)
        var values = try index(device)
        // Never drop a new selection that raced an older snapshot.
        for saved in snapshot {
            guard let index = values.firstIndex(where: { $0.grant == saved.grant }),
                  values[index].pendingUntil == saved.pendingUntil else { continue }
            if known.contains(saved.grant) {
                values[index] = Item(grant: saved.grant, pendingUntil: nil)
            } else if (saved.pendingUntil ?? .distantPast) < now {
                try remove(device.key + "." + saved.grant.resource.uuidString)
                values.remove(at: index)
            }
        }
        try set(values, device)
    }
}
