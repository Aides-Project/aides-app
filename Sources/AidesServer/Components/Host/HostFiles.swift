import AidesCore
import Foundation

private actor HostFileBuffer {
    var data = Data()
    func add(_ bytes: Data) { data.append(bytes) }
}

enum HostFiles {
    private static let attachmentProviders: Set<String> = ["fastmail","outlook","gmail","imap","icloud","smtp","icloudsmtp"]

    static func scope(_ request: HostRequest) async throws -> HostFileScope {
        try await request.check()
        let binding = request.binding
        let state = await request.store.snapshot()
        guard let workspace = state.workspaceID, let generation = binding.generation,
              let package = state.installed?[binding.component], let build = package.generation,
              let target = request.target, state.devices?.host == target,
              let resource = request.selector, request.settings["resources"]?.strings.contains(resource) == true,
              ["file","format","system"].contains(request.capability) ||
                (request.capability == "model" && request.action == "generate" && request.caller == "view" &&
                 request.profile == "translation" && request.input["handle"]?.stringValue != nil) ||
                (request.capability == "service" && request.action == "create" && request.caller == "view"
                 && attachmentProviders.contains(request.profile ?? "") && request.operation["id"] == .string("attach")
                 && resource == "attachments"),
              request.capability != "system" || request.action == "ocr",
              request.caller == "view" || request.caller == "agent" && request.localModel == true ||
                request.caller == "widget" && request.capability == "file" && request.action == "list"
        else { throw ComponentAdapterError.denied }
        return HostFileScope(workspace: workspace, installation: binding.component,
            package: build.uuidString + "/" + package.manifest.version + "/" + (package.digest ?? ""),
            area: binding.area, epoch: state.componentEpoch(binding),
            binding: binding.id, generation: generation, version: binding.version,
            device: request.device, target: target, resource: resource, caller: request.caller)
    }

    static func check(_ request: HostRequest, file: HostFile) async throws {
        try await request.check()
        // A still-live handle from another task can share the same binding.
        if let target = request.mailBasis?.namedFile {
            guard case let .external(pin) = file.source, let name = pin.name, target.matches(name),
                  let source = try HostFileSelection.grants(request.settings)["source"],
                  source.resource == request.selector, source.actions.contains("read"),
                  source.pin.root == pin.root, source.pin.identity == pin.identity
            else { throw ComponentAdapterError.denied }
        }
        if let download = file.nextcloudDownload {
            try download.check(request, in: await request.store.snapshot())
        }
        if case .managed(_, let document) = file.source {
            let state = await request.store.snapshot()
            guard try state.grantedDocuments(request.binding, slot: request.selector, permission: "read").contains(where: {
                $0.id == document.id && $0.version == document.version && $0.digest == document.digest &&
                    $0.generation == document.generation
            }) else { throw ComponentAdapterError.denied }
        }
    }

    static func stream(_ request: HostRequest, handle: String, limit: Int, range: Range<Int>? = nil,
                       consume: @Sendable (Data) async throws -> Void) async throws -> String {
        let key = try await scope(request)
        guard request.caller != "widget", request.action != "list" else { throw ComponentAdapterError.denied }
        return try await HostFileVault.shared.stream(handle, scope: key, limit: limit, range: range,
            check: { try await check(request, file: $0) }, consume: consume)
    }

    static func read(_ request: HostRequest, handle: String, limit: Int) async throws -> Data {
        let buffer = HostFileBuffer()
        _ = try await stream(request, handle: handle, limit: min(limit, 64 << 20)) { await buffer.add($0) }
        try await request.check()
        return await buffer.data
    }

    static func readRange(_ request: HostRequest, handle: String, range: Range<Int>) async throws -> Data {
        let buffer = HostFileBuffer()
        _ = try await stream(request, handle: handle, limit: 256 << 10, range: range) { await buffer.add($0) }
        try await request.check()
        return await buffer.data
    }

    static func stage(_ request: HostRequest, name: String, bytes: Data) async throws -> CJ {
        guard request.capability == "format", ["render","transform"].contains(request.action) else {
            throw ComponentAdapterError.denied
        }
        let key = try await scope(request)
        var file = try HostFile.stage(bytes, name: name)
        // FormatInvocation validates these inputs before opening the worker.
        // Flatten dependencies, so a second transform cannot shed a template,
        // an attachment or its expiry by wrapping it in another staged handle.
        let main = request.input["handle"]?.stringValue
        var dependencies = Set<String>()
        for token in (main.map { [$0] } ?? []) + (request.input["attachments"]?.strings ?? []) {
            let source = try await HostFileVault.shared.resolve(token, scope: key, action: "read")
            try await check(request, file: source)
            dependencies.insert(token)
            dependencies.formUnion(source.dependencies)
            guard dependencies.count <= 64 else { throw ComponentAdapterError.limit }
            if request.action == "transform", main == token {
                file.original = source.original ?? (source.kind == "external" ? token : nil)
            }
        }
        file.dependencies = dependencies.sorted()
        guard case .staged(_, let digest) = file.source else { throw ComponentAdapterError.failed }
        try await request.check()
        return try await file.metadata(HostFileVault.shared.issue(file, scope: key), digest: digest)
    }

    static func withTarget<T: Sendable>(_ request: HostRequest, handle: String, action: String,
                                        _ body: @Sendable (Int32, String?) throws -> T) async throws -> T {
        guard request.capability == "file", ["create","update","move","delete"].contains(action),
              request.action == action || request.action == "move" && action == "create" else {
            throw ComponentAdapterError.denied
        }
        let key = try await scope(request)
        let file = try await HostFileVault.shared.resolve(handle, scope: key, action: action)
        guard case .external(let pin) = file.source, (pin.name == nil) == (action == "create") else {
            throw ComponentAdapterError.denied
        }
        try await request.check()
        var entered = false
        do {
            return try pin.withParent { fd in
                try Task.checkCancellation()
                entered = true
                return try body(fd, pin.name)
            }
        } catch {
            if entered || error is CancellationError { throw error }
            throw ComponentAdapterError.conflict
        }
    }
}
