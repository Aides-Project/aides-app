import AidesCore
import Darwin
import Foundation

/// Projection-only profiles. Never mint a token for pinned metadata or
/// diagnostic rows, and never send the host alias to an agent.
enum FileMetadataHost {
    private static func source(_ grants: [String: ComponentFileGrant], _ scope: HostFileScope) throws -> ComponentFilePin {
        guard let source = grants["source"], source.resource == scope.resource, source.metric == nil,
              source.actions.contains("list") else { throw ComponentAdapterError.denied }
        return source.pin
    }

    static func pinned(_ request: HostRequest, scope: HostFileScope) throws -> CJ {
        guard request.caller == "widget" else { throw ComponentAdapterError.denied }
        guard let fields = request.input.objectValue, Set(fields.keys).isSubset(of: ["resource"]) else {
            throw ComponentAdapterError.invalid
        }
        let pin = try source(HostFileSelection.grants(request.settings), scope)
        guard let name = pin.name else { throw ComponentAdapterError.denied }
        try FileSaveDisk.checked { try pin.withParent { _ in } }
        let file = HostFile(source: .external(pin), name: name, size: pin.size, actions: [])
        return .object(["items": .array([.object(["name": .string(name), "size": .int(pin.size),
                                                  "mediaType": .string(file.mediaType)])])])
    }

    static func scope(_ request: HostRequest, scope: HostFileScope) async throws -> CJ {
        guard request.caller == "view" else { throw ComponentAdapterError.denied }
        guard let fields = request.input.objectValue, Set(fields.keys).isSubset(of: ["resource","offset","limit","summaryOnly"]),
              case let .bool(summaryOnly) = fields["summaryOnly"] ?? .bool(false),
              let offset = (fields["offset"] ?? .int(0)).intValue,
              let limit = (fields["limit"] ?? .int(100)).intValue else { throw ComponentAdapterError.invalid }
        guard (0...10_000).contains(offset), (1...200).contains(limit) else { throw ComponentAdapterError.limit }
        let grants = try HostFileSelection.grants(request.settings)
        let pin = try source(grants, scope)
        guard pin.name == nil else { throw ComponentAdapterError.denied }
        let state = await request.store.snapshot()
        guard state.devices?.host == scope.target,
              let host = state.devices?.uniqueProfile(scope.target), host.verifiedHost == true,
              FileAction.leaf(host.alias) else { throw ComponentAdapterError.unavailable }
        let names = try FileSaveDisk.checked { try pin.withParent(hardLinks) }
        try await request.check()
        let rows = names.dropFirst(offset).prefix(limit).map {
            CJ.object(["name": .string($0), "status": .string("hardLink")])
        }
        var result: [String: CJ] = ["host": .string(host.alias), "source": .string(try label(pin)),
            "offset": .int(offset + rows.count), "more": .bool(offset + rows.count < names.count)]
        if let output = grants["output"], output.resource == scope.resource, output.actions.contains("create") {
            result["output"] = .string(try label(output.pin))
        }
        // Native tables consume rows. Keep the device label separate from skipped file names.
        if summaryOnly { return .object(["items": .array([.object(result)])]) }
        result["items"] = .array(rows)
        return .object(result)
    }

    private static func label(_ pin: ComponentFilePin) throws -> String {
        let name = pin.root.lastPathComponent
        guard pin.name == nil, FileAction.leaf(name) else { throw ComponentAdapterError.denied }
        try FileSaveDisk.checked { try pin.withParent { _ in } }
        return name
    }

    // Match file.list's scan budget. Stat only validated leaves under the
    // selected directory descriptor. Do not open a link, even to inspect it.
    private static func hardLinks(_ parent: Int32) throws -> [String] {
        let fd = dup(parent)
        guard fd >= 0 else { throw ComponentAdapterError.failed }
        guard let stream = fdopendir(fd) else { close(fd); throw ComponentAdapterError.failed }
        defer { closedir(stream) }
        var names = [String]()
        for index in 0...2_000 {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw ComponentAdapterError.failed }
                return names.sorted()
            }
            guard index < 2_000 else { throw ComponentAdapterError.limit }
            let bytes = withUnsafeBytes(of: item.pointee.d_name) { Array($0.prefix { $0 != 0 }) }
            guard let name = String(bytes: bytes, encoding: .utf8), (try? ComponentFilePin.validate(name)) != nil else {
                continue
            }
            var info = stat()
            if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
               info.st_nlink > 1 { names.append(name) }
        }
        throw ComponentAdapterError.limit
    }
}
