import AidesCore
import Foundation
import Security

struct IWorkAccess: Sendable {
    let vault: AppleFileVault
    let protected: @MainActor @Sendable () throws -> [String]

    @MainActor
    init(vault: AppleFileVault, protected: @escaping @MainActor @Sendable () throws -> [String]) throws {
        _ = try protected()
        self.vault = vault
        self.protected = protected
    }

    /// Templates and presentation controls do not stage files. Pin their
    /// checks to this device session just as a staged operation would.
    @MainActor
    static func grantCheck(_ request: AppleServiceRequest, roots: AppleFileRoots = .shared) async throws
        -> @Sendable () async throws -> Void {
        let call = request.invocation
        let access = try roots.iWorkAccess(call)
        let check: @Sendable () async throws -> Void = {
            try await request.check()
            _ = try await access.protected()
            do { _ = try await access.vault.load(call, as: IWorkBookmark.self) }
            catch { throw AppleFailure.revoked }
            try await request.check()
            _ = try await access.protected()
        }
        try await check()
        return check
    }
}

struct IWorkChoice: Sendable {
    let document: URL?
    let image: URL?
    let folder: URL?

    func close() {
        document?.stopAccessingSecurityScopedResource()
        image?.stopAccessingSecurityScopedResource()
        folder?.stopAccessingSecurityScopedResource()
    }
}

struct IWorkEntry: Codable, Sendable {
    private let identity: AppleFileIdentity
    private let path: String
    private let bookmark: Data
    private let scoped: Bool
    let revision: String?
    var name: String { identity.name }
    var cloud: Bool { identity.ubiquitous }
    var keynote: Bool { name.lowercased().hasSuffix(".key") }

    init(_ url: URL, folder: Bool = false, keynote: Bool = false, protected: [String]) throws {
        try AppleFileChain.authorize(url, protected: protected)
        identity = try AppleFileIdentity.read(url, keynote: keynote ? KeynoteDestination(url.lastPathComponent) : nil)
        guard identity.kind == (folder ? .folder : .file) else { throw AppleFailure.unsupported }
        path = url.path
        let metadata = try Self.inspect(url, cloud: identity.ubiquitous, keynote: keynote)
        revision = folder ? nil : metadata.revision
        guard let task = SecTaskCreateFromSelf(nil) else { throw AppleFailure.unavailable }
        scoped = SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
        var options = URL.BookmarkCreationOptions()
        if scoped {
            options.insert(.withSecurityScope)
            if !folder { options.insert(.securityScopeAllowOnlyReadAccess) }
        }
        bookmark = try url.bookmarkData(options: options)
        _ = try verify(url, protected: protected)
    }

    private static func inspect(_ url: URL, cloud: Bool, keynote: Bool) throws -> DeviceFileMetadata {
        let meta = try keynote ? DeviceFileSnapshot.inspectKeynote(url, iCloud: cloud).metadata :
            DeviceFileCoordinator.metadata(url, iCloud: cloud)
        guard meta.state != .conflict else { throw AppleFailure.conflict }
        guard meta.isLocal, ![.cloudOnly, .downloading, .error, .unknown].contains(meta.state),
              !cloud || meta.issue != "refresh" else { throw DeviceFileCoordinator.failure(meta.issue) }
        return meta
    }

    func verify(_ url: URL, protected: [String]) throws -> DeviceFileMetadata {
        try AppleFileChain.authorize(url, protected: protected)
        guard url.path == path, try AppleFileIdentity.read(url, keynote: keynote ? KeynoteDestination(name) : nil) == identity
        else { throw AppleFailure.revoked }
        let meta = try Self.inspect(url, cloud: cloud, keynote: keynote)
        guard revision == nil || revision == meta.revision else { throw AppleFailure.conflict }
        return meta
    }

    func open(protected: [String]) throws -> URL {
        var stale = false
        var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        if scoped { options.insert(.withSecurityScope) }
        let url = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil,
                          bookmarkDataIsStale: &stale)
        guard !stale, !scoped || url.startAccessingSecurityScopedResource() else { throw AppleFailure.revoked }
        do {
            _ = try verify(url, protected: protected)
            return url
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    func read(_ url: URL, expires: Date, image: Bool = false,
              check: @escaping @Sendable () async throws -> Void) async throws -> Data {
        guard let revision else { throw AppleFailure.invalid }
        let files = DeviceFileCoordinator(iCloud: cloud, expires: expires, check: check)
        if keynote { return try await files.readKeynote(url, revision: revision) }
        return try await files.read(url, revision: revision, allowDownload: false,
                                    maxBytes: image ? IWorkFormat.imageLimit : IWorkFormat.documentLimit)
    }
}

/// The vault stores this locally under the same generation as the native
/// picker. No bookmark bytes, path, file name or digest go into the handle.
struct IWorkBookmark: AppleBookmarkRecord {
    let grant: AppleFileGrant
    let device: AppleFileDevice
    let area: UUID
    let project: UUID?
    let installation: UUID
    let component: String
    let actions: Set<String>
    let document: IWorkEntry?
    let image: IWorkEntry?
    let folder: IWorkEntry?

    var version: String {
        DeviceFileSnapshot.digest([grant.resource.uuidString, document?.revision ?? "", image?.revision ?? ""]
            .joined(separator: ":"))
    }

    func permits(_ call: AppleInvocation) -> Bool {
        guard !call.authorization, call.mutation, call.approver != nil, grant.profile == call.profile,
              grant.resource.uuidString == call.resource, grant.binding == call.binding, grant.generation == call.generation,
              device.workspace == call.workspace, device.target == call.target, area == call.area,
              project == nil || project == call.project, installation == call.installation,
              component == call.component, actions.contains(call.operation),
              let route = AppleRoute.resolve(profile: call.profile, operation: call.operation) else { return false }
        // Resolving a template token reads the application's template or
        // theme catalog even for a create request. Blank creation needs no list.
        if call.operation == "create", !actions.contains("templates") {
            let field = call.profile == AutomationTarget.keynote.profile ? "theme" : "template"
            if let choice = call.input[field], choice != .string("") { return false }
        }
        return route.callers.contains(call.caller)
    }

    static func create(_ choice: IWorkChoice, request: AppleSourceRequest, target: AutomationTarget,
                       access: IWorkAccess) async throws -> Self {
        let call = request.invocation
        guard call.authorization, !call.mutation, call.operation == "selectSource", call.caller == "view",
              call.resource.isEmpty, call.profile == target.profile, let suffix = target.nativeExtension,
              !request.actions.isEmpty, request.actions.allSatisfy({
                  AppleRoute.resolve(profile: target.profile, operation: $0) != nil
              }) else { throw AppleFailure.unauthorized }
        let actions = Set(request.actions)
        let requiresDocument = !actions.isSubset(of: ["create", "templates"])
        let requiresOutput = !actions.isSubset(of: ["inspect", "templates", "open", "present", "next", "previous", "stop"])
        guard (choice.folder != nil) == requiresOutput,
              choice.document != nil ? requiresDocument : (!requiresDocument || actions.contains("create")),
              choice.image == nil || (choice.document != nil && actions.contains("image")),
              choice.document == nil || choice.document?.pathExtension.lowercased() == suffix else { throw AppleFailure.invalid }
        try await request.check()
        let protected = try await access.protected()
        let record = try DeviceFileSnapshot.withoutHydration {
            try Self(grant: .init(binding: call.binding, generation: call.generation, resource: UUID(), profile: call.profile),
                     device: .init(workspace: call.workspace, target: call.target),
                     area: call.area, project: call.project, installation: call.installation, component: call.component,
                     actions: actions,
                     document: choice.document.map { try IWorkEntry($0, keynote: target == .keynote, protected: protected) },
                     image: choice.image.map { try IWorkEntry($0, protected: protected) },
                     folder: choice.folder.map { try IWorkEntry($0, folder: true, protected: protected) })
        }
        let check: @Sendable () async throws -> Void = {
            try await request.check()
            try record.validate(choice, protected: await access.protected())
        }
        if let entry = record.document, let url = choice.document {
            let bytes = try await entry.read(url, expires: request.expires, check: check)
            if !entry.keynote { try IWorkFormat.native(bytes, target: target) }
        }
        if let image = record.image, let url = choice.image {
            let bytes = try await image.read(url, expires: request.expires, image: true, check: check)
            _ = try IWorkFormat.png(bytes, suffix: url.pathExtension.lowercased())
        }
        try await check()
        try await access.vault.insert(record, expires: request.expires)
        do { try await check() }
        catch {
            try? await access.vault.discard(record.grant, device: record.device)
            throw error
        }
        return record
    }

    func validate(_ choice: IWorkChoice, protected: [String]) throws {
        if let url = choice.document { _ = try document?.verify(url, protected: protected) }
        if let url = choice.image { _ = try image?.verify(url, protected: protected) }
        if let url = choice.folder { _ = try folder?.verify(url, protected: protected) }
    }

    func open(source: Bool, image needsImage: Bool, output: Bool, protected: [String]) throws -> IWorkChoice {
        guard !source || document != nil, !needsImage || image != nil, !output || folder != nil else {
            throw AppleFailure.unauthorized
        }
        var doc: URL?, picture: URL?
        do {
            return try DeviceFileSnapshot.withoutHydration {
                if source { doc = try document?.open(protected: protected) }
                if needsImage { picture = try image?.open(protected: protected) }
                return try IWorkChoice(document: doc, image: picture, folder: output ? folder?.open(protected: protected) : nil)
            }
        } catch {
            doc?.stopAccessingSecurityScopedResource()
            picture?.stopAccessingSecurityScopedResource()
            throw error
        }
    }
}
