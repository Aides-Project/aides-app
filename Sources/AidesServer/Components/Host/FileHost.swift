import AidesCore
import Foundation

enum FileHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        let scope = try await HostFiles.scope(request)
        let result: CJ
        if LogHost.handles(request.execution) {
            result = try await LogHost.execute(request, scope: scope)
            try await request.check()
            return result
        }
        switch request.action {
        case "list" where request.profile == "pinned": result = try FileMetadataHost.pinned(request, scope: scope)
        case "read" where request.profile == "scope": result = try await FileMetadataHost.scope(request, scope: scope)
        case "list": result = try await list(request, scope: scope)
        case "read" where request.profile == "rename": result = try await FileRuleHost.rename(request, scope: scope)
        case "read" where request.profile == "duplicates": result = try await FileRuleHost.duplicates(request, scope: scope)
        case "read" where request.profile == "plan": result = try await FileSavePlan.make(request, preview: true).report
        case "read" where request.profile == "compare": result = try await FileSaveHost.compare(request, scope: scope)
        case "read" where request.profile == "receipt": result = try await FileSaveHost.receipt(request, scope: scope)
        case "read":
            guard let token = request.input["handle"]?.stringValue else { throw ComponentAdapterError.invalid }
            let file = try await HostFileVault.shared.resolve(token, scope: scope, action: "read")
            let digest = try await HostFiles.stream(request, handle: token, limit: 1 << 30) { _ in }
            var fields = file.metadata(token, digest: digest).objectValue ?? [:]
            if request.input["transfer"] == .bool(true) {
                let transfer = try await HostFileTransfer.shared.begin(request, scope: scope, handle: token, digest: digest)
                fields["transfer"] = .string(transfer)
            }
            result = .object(fields)
        case "preview": result = try await FilePreviewHost.execute(request)
        case "create", "update", "move", "delete": result = try await FileSaveHost.execute(request)
        default: throw ComponentAdapterError.denied
        }
        try await request.check()
        return result
    }

    private static func list(_ request: HostRequest, scope: HostFileScope) async throws -> CJ {
        let offset = request.input["offset"]?.intValue ?? 0, limit = request.input["limit"]?.intValue ?? 100
        guard (0...10_000).contains(offset), (1...200).contains(limit) else { throw ComponentAdapterError.limit }
        let grants = try HostFileSelection.grants(request.settings)
        var items = [HostFile](), more = false, directory: String?
        if let source = grants["source"], source.resource == scope.resource {
            let pin = source.pin
            guard source.metric == nil, source.actions.contains("list") || pin.name != nil else { throw ComponentAdapterError.denied }
            if let name = pin.name {
                try pin.withParent { _ in }
                if offset == 0 {
                    items = [HostFile(source: .external(pin), name: name, size: pin.size, actions: source.actions)]
                }
            } else {
                // List only the live, originally selected root. Discard the whole
                // page if it changed while scanning. Never follow a child link.
                try pin.withParent { _ in }
                var names = try ChatAttachmentFiles.list(in: pin.root).filter {
                    !$0.hasSuffix("/") && (try? ComponentFilePin.validate($0)) != nil
                }
                let folded = names.map { $0.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) }
                guard Set(folded).count == names.count else { throw ComponentAdapterError.conflict }
                if let target = request.mailBasis?.namedFile { names = names.filter(target.matches) }
                items = try pin.withParent { fd in
                    try names.dropFirst(offset).prefix(limit).map { name in
                        let child = try pin.child(name, at: fd)
                        return HostFile(source: .external(child), name: name, size: child.size, actions: source.actions)
                    }
                }
                more = names.count > offset + items.count
            }
        } else if request.settings["slots"]?[scope.resource] != nil {
            let state = await request.store.snapshot()
            guard let host = request.host else { throw ComponentAdapterError.unavailable }
            let registry = ComponentRegistry(workspace: host.directory)
            let documents = try state.grantedDocuments(request.binding, slot: scope.resource, permission: "list")
            items = try documents.dropFirst(offset).prefix(limit).map { doc in
                let pin = try ComponentFilePin.choose(registry.file(doc.id), directory: false)
                return HostFile(source: .managed(pin, doc), name: doc.name, size: pin.size, actions: ["read"])
            }
            more = documents.count > offset + items.count
        } else if grants["output"]?.resource != scope.resource { throw ComponentAdapterError.denied }

        try await request.check()
        if request.mailBasis?.namedFile == nil, let grant = grants["output"], grant.resource == scope.resource, request.caller != "widget" {
            try grant.pin.withParent { _ in }
            let file = HostFile(source: .external(grant.pin), name: grant.pin.root.lastPathComponent, size: 0, actions: grant.actions)
            directory = try await HostFileVault.shared.issue(file, scope: scope)
        }
        var page = [CJ]()
        for item in items {
            let token = try await HostFileVault.shared.issue(item, scope: scope)
            page.append(item.metadata(token))
        }
        var output: [String:CJ] = ["items":.array(page), "more":.bool(more), "offset":.int(offset + items.count)]
        output["directory"] = directory.map(CJ.string)
        return .object(output)
    }
}
