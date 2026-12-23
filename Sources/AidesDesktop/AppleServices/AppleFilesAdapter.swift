import AidesCore
import CryptoKit
import Darwin
import Foundation

typealias AppleFilePresentation = @MainActor @Sendable
    (AppleServiceRequest, AppleFileRoot, DeviceFileMetadata) async throws -> ComponentJSON

@MainActor
struct AppleFilesAdapter: AppleServiceAdapter {
    let profile = "apple.files"
    private let roots: AppleFileRoots
    private let present: AppleFilePresentation?
    private let dismiss: @MainActor @Sendable () -> Void
    private let operations: [String]
    private static let transferLimit = FileCopyPlan.maximumBytes

    init(roots: AppleFileRoots = .shared, presenter: DevicePresentation = DevicePresentation()) {
        self.init(roots: roots, presentation: { request, item, metadata in
            guard let id = request.invocation.input["id"]?.stringValue, !id.isEmpty else { throw AppleFailure.invalid }
            return try await presenter.present(request, item: item, metadata: metadata) {
                // Disconnect and reconciliation synchronously invalidate these
                // handles, even while metadata or application lookup is in flight.
                guard try roots.descendants(id, grant: item.grant) == item.chain.children else { throw AppleFailure.revoked }
            }
        }, dismiss: { presenter.preview.dismiss() })
    }

    init(roots: AppleFileRoots = .shared,
         presentation: AppleFilePresentation?,
         dismiss: @escaping @MainActor @Sendable () -> Void = {}) {
        self.roots = roots
        self.present = presentation
        self.dismiss = dismiss
        operations = ["browse", "details", "download", "read", "create"] +
            (presentation == nil ? [] : ["reveal", "open", "preview", "grapher"])
    }

    func disconnect() {
        dismiss()
        roots.clearHandles()
    }

    func status() async -> AppleServiceStatus {
        var supported = operations
        if present != nil, await !DevicePresentationApp.hasGrapher() {
            supported.removeAll { $0 == "grapher" }
        }
        return .init(profile: profile, access: .limited, operations: supported)
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let supported = await status().operations
        guard request.actions.allSatisfy(supported.contains) else { throw AppleFailure.unsupported }
        return try await roots.selectSource(request)
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        guard operations.contains(call.operation), !call.authorization, call.profile == profile,
              call.caller == "view", call.mutation == !["browse", "details", "read"].contains(call.operation),
              !(call.mutation || call.operation == "read") || call.approver != nil,
              let input = call.input.objectValue else { throw AppleFailure.invalid }
        return try await roots.withRoot(request) { root in
            switch call.operation {
            case "browse":
                guard input.count == 4, let folder = input["folder"]?.stringValue,
                      let query = input["query"]?.stringValue, query.utf8.count <= 512,
                      let offset = input["offset"]?.intValue, (0...4096).contains(offset),
                      let limit = input["limit"]?.intValue, (1...100).contains(limit) else { throw AppleFailure.invalid }
                let node = try roots.resolve(folder, in: root)
                guard folder.isEmpty || node.kind == .folder else { throw AppleFailure.invalid }
                return try await browse(node, offset: offset, limit: limit, query: query)
            case "create":
                return try await create(request, root: root, input: input)
            default:
                guard input.count == 2, let id = input["id"]?.stringValue,
                      let version = input["version"]?.stringValue,
                      !id.isEmpty || call.operation == "details" else { throw AppleFailure.invalid }
                let item = try roots.resolve(id, in: root)
                try await item.check()
                let metadata = try await Self.metadata(item)
                guard (id.isEmpty && version.isEmpty) || metadata.revision == version else {
                    throw AppleFailure.conflict
                }
                let coordinator = DeviceFileCoordinator(iCloud: item.location == .iCloud, expires: request.expires,
                                                       check: { try await item.check() })
                switch call.operation {
                case "details":
                    try await item.check()
                    return .object(describe(item, metadata, id: id))
                case "download":
                    let actual = try await coordinator.prepareContent(item.url, revision: version,
                                                                     allowDownload: true,
                                                                     maxBytes: FileLocationAction.maximumDeviceDownloadBytes)
                    return .object(describe(item, actual, id: id))
                case "read":
                    guard item.kind == .file else { throw AppleFailure.unsupported }
                    let data = try await coordinator.read(item.url, revision: version, allowDownload: false,
                                                          maxBytes: Self.transferLimit)
                    return .object(["bytes": .string(data.base64EncodedString()), "size": .number(Double(data.count)),
                                    "digest": .string(Self.digest(data)), "version": .string(version)])
                case "open", "preview", "grapher", "reveal":
                    guard let present else { throw AppleFailure.unsupported }
                    try await item.check()
                    return try await present(request, item, metadata)
                default: throw AppleFailure.unsupported
                }
            }
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func create(_ request: AppleServiceRequest, root: AppleFileRoot,
                        input: [String: ComponentJSON]) async throws -> ComponentJSON {
        guard input.count == 5, let id = input["folder"]?.stringValue,
              let revision = input["version"]?.stringValue, !revision.isEmpty,
              let name = input["name"]?.stringValue, (try? ComponentFilePin.validate(name)) != nil,
              let encoded = input["bytes"]?.stringValue, encoded.utf8.count <= Self.transferLimit * 4 / 3,
              let data = Data(base64Encoded: encoded), data.count <= Self.transferLimit,
              let digest = input["digest"]?.stringValue, Self.digest(data) == digest else { throw AppleFailure.invalid }
        let folder = try roots.resolve(id, in: root)
        guard folder.kind == .folder else { throw AppleFailure.invalid }
        let coordinator = DeviceFileCoordinator(iCloud: folder.location == .iCloud, expires: request.expires,
                                                 check: { try await folder.check() })
        let receipt = try await coordinator.saveCopy(data, to: folder.url, revision: revision, name: name)
        do {
            let item = try await Self.child(name, of: folder)
            try await item.check()
            guard try await Self.metadata(item).revision == receipt.revision else { throw AppleFailure.unknown }
            var output = describe(item, receipt)
            output["digest"] = .string(digest)
            return .object(output)
        } catch { throw AppleFailure.unknown }
    }

    private func describe(_ item: AppleFileRoot, _ metadata: DeviceFileMetadata,
                          id: String = "") -> [String: ComponentJSON] {
        var fields: [String: ComponentJSON] = [
            "id": .string(id.isEmpty ? roots.issue(item) : id),
            "name": .string(item.chain.item.name), "kind": .string(item.kind.rawValue),
            "version": .string(metadata.revision), "status": .string(metadata.state.rawValue),
            "location": .string(item.location.rawValue)
        ]
        if let bytes = metadata.byteCount { fields["size"] = .number(Double(bytes)) }
        if let issue = metadata.issue { fields["issue"] = .string(issue) }
        return fields
    }

    @concurrent private static func metadata(_ item: AppleFileRoot) async throws -> DeviceFileMetadata {
        try DeviceFileCoordinator.metadata(item.url, iCloud: item.location == .iCloud)
    }

    @concurrent private static func child(_ name: String, of folder: AppleFileRoot) async throws -> AppleFileRoot {
        try folder.item(folder.chain.child(name))
    }

    private func browse(_ folder: AppleFileRoot, offset: Int, limit: Int, query: String) async throws -> ComponentJSON {
        try await folder.check()
        let before = try await Self.metadata(folder)
        let names = try await Self.names(in: folder, query: query)
        guard offset <= names.count else { throw AppleFailure.conflict }
        let page = names.dropFirst(offset).prefix(limit)
        var rows = [ComponentJSON]()
        var partial = false
        for name in page {
            try Task.checkCancellation()
            do {
                let item = folder.kind == .folder ? try await Self.child(name, of: folder) : folder
                let metadata = try await Self.metadata(item)
                rows.append(.object(describe(item, metadata)))
            } catch is CancellationError { throw AppleFailure.cancelled }
            catch { partial = true }
        }
        try await folder.check()
        guard try await Self.metadata(folder).revision == before.revision else { throw AppleFailure.conflict }
        let next = offset + page.count
        return .object(["items": .array(rows), "offset": .number(Double(next)), "more": .bool(next < names.count),
                        "status": .string(partial ? "partial" : rows.isEmpty ? "empty" : "ok")])
    }

    /// Bounded current-level enumeration only. Never enumerate package contents
    /// or use a URL listed by the file provider as a new root.
    @concurrent private static func names(in folder: AppleFileRoot, query: String) async throws -> [String] {
        func includes(_ name: String) -> Bool {
            query.isEmpty || name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        guard folder.kind == .folder else {
            let name = folder.chain.item.name
            return includes(name) ? [name] : []
        }
        do {
            return try DeviceFileSnapshot.withoutHydration {
                try ChatAttachmentFiles.withDirectory(in: folder.url) { fd in
                    let item = folder.chain.item
                    var statInfo = stat()
                    guard fstat(fd, &statInfo) == 0, statInfo.st_dev == item.volume, statInfo.st_ino == item.inode,
                          statInfo.st_birthtimespec.tv_sec == item.birthSeconds,
                          statInfo.st_birthtimespec.tv_nsec == item.birthNanoseconds else { throw AppleFailure.conflict }
                    let copy = dup(fd)
                    guard copy >= 0 else { throw AppleFailure.unavailable }
                    guard let dir = fdopendir(copy) else { close(copy); throw AppleFailure.unavailable }
                    defer { closedir(dir) }
                    var names = [String]()
                    var count = 0
                    while true {
                        try Task.checkCancellation()
                        errno = 0
                        guard let record = readdir(dir) else {
                            guard errno == 0 else { throw AppleFailure.unavailable }
                            break
                        }
                        let length = Int(record.pointee.d_namlen)
                        guard let name = withUnsafeBytes(of: record.pointee.d_name, {
                            String(bytes: $0.prefix(length), encoding: .utf8)
                        }), name != ".", name != ".." else { continue }
                        count += 1
                        guard count <= 4096 else { throw AppleFailure.tooLarge }
                        if (try? ComponentFilePin.validate(name)) != nil, includes(name) { names.append(name) }
                    }
                    return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
                }
            }
        } catch let failure as AppleFailure { throw failure }
        catch is CancellationError { throw AppleFailure.cancelled }
        catch { throw AppleFailure.unauthorized }
    }
}
