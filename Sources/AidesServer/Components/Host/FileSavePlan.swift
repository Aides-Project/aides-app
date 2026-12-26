import AidesCore
import Foundation

/// One resolved effect. No serialized path, digest, version or claimed
/// permission from a connector is used as authority.
struct FileSaveStep: Sendable {
    let action: String
    let name: String
    let target: String
    let pin: ComponentFilePin
    let source: ComponentFilePin?
    let content: HostFile?
    let token: String?
    let raw: CJ

    var targetAction: String { action == "move" ? "create" : action }
    var key: String { pin.identity + "/" + FileSaveDisk.folded(name) }
    var sourceKey: String? {
        guard let source, let leaf = source.name else { return nil }
        return source.identity + "/" + FileSaveDisk.folded(leaf)
    }

    static func resolve(_ raw: CJ, action: String, request: HostRequest, scope: HostFileScope) async throws -> Self {
        try await request.check()
        guard let fields = raw.objectValue else { throw ComponentAdapterError.invalid }
        let folder = raw["folder"] == .bool(true)
        let expected: Set<String>
        switch action {
        case "create": expected = ["directory","name",folder ? "folder" : "handle"]
        case "update": expected = ["handle","staged"]
        case "move": expected = ["handle","directory","name"]
        case "delete": expected = ["handle"]
        default: throw ComponentAdapterError.invalid
        }
        guard Set(fields.keys) == expected else { throw ComponentAdapterError.invalid }
        let vault = HostFileVault.shared
        let handle = raw["handle"]?.stringValue ?? ""
        var original: ComponentFilePin?
        if action != "create" {
            let file = try await vault.resolve(handle, scope: scope, action: action)
            guard case .external(let pin) = file.source, pin.name != nil else { throw ComponentAdapterError.denied }
            try FileSaveDisk.checked { try pin.withParent { _ in } }
            original = pin
        }
        let target: String, pin: ComponentFilePin, name: String
        if let original, let leaf = original.name, action != "move" {
            target = handle
            pin = original
            name = leaf
        } else {
            guard let directory = raw["directory"]?.stringValue, let leaf = raw["name"]?.stringValue,
                  (try? ComponentFilePin.validate(leaf)) != nil else { throw ComponentAdapterError.invalid }
            let output = try await vault.resolve(directory, scope: scope, action: "create")
            guard case .external(let parent) = output.source, parent.name == nil else { throw ComponentAdapterError.denied }
            try FileSaveDisk.checked { try parent.withParent { try FileSaveDisk.vacant(leaf, in: $0) } }
            if let original, parent.identity.split(separator: ":").first != original.identity.split(separator: ":").first {
                throw ComponentAdapterError.unavailable
            }
            target = directory
            pin = parent
            name = leaf
        }
        var content: HostFile?, token: String?
        if action == "update" || (action == "create" && !folder) {
            // Native View can pass $result.file as a whole, but cannot
            // dereference its nested handle. Only use the opaque handle to
            // resolve authority and compare all supplied metadata to the vault.
            let reference = raw[action == "create" ? "handle" : "staged"]
            guard let input = reference?.stringValue ?? reference?["handle"]?.stringValue else {
                throw ComponentAdapterError.invalid
            }
            let file = try await vault.resolve(input, scope: scope, action: "read")
            if request.binding.entry == "nextcloud" {
                guard file.nextcloudDownload != nil, reference?.objectValue != nil,
                      let output = try HostFileSelection.grants(request.settings)["output"],
                      output.pin == pin, output.binding == scope.binding, output.actions == ["create"],
                      output.area == scope.area, output.target == scope.target, output.entry == "nextcloud",
                      output.installation == scope.installation, output.resource.utf8.elementsEqual(scope.resource.utf8)
                else { throw ComponentAdapterError.denied }
            }
            if reference?.objectValue != nil {
                guard case .staged(_, let digest) = file.source,
                      reference == file.metadata(input, digest: digest) else { throw ComponentAdapterError.denied }
            }
            if action == "update" {
                guard case .staged = file.source, file.original == handle else { throw ComponentAdapterError.denied }
                _ = try await vault.resolve(handle, scope: scope, action: "read")
            }
            guard file.size <= 256 << 20 else { throw ComponentAdapterError.limit }
            for item in file.dependencies + [input] {
                _ = try await HostFiles.stream(request, handle: item, limit: 0, range: 0..<0) { _ in }
            }
            content = file
            token = input
        }
        if let before = content?.name ?? original?.name {
            guard (before as NSString).pathExtension.lowercased() == (name as NSString).pathExtension.lowercased() else {
                throw ComponentAdapterError.invalid
            }
        }
        return Self(action: action, name: name, target: target, pin: pin, source: original,
                    content: content, token: token, raw: raw)
    }

    func review(id: UUID) -> String {
        var details = [String]()
        func describe(_ pin: ComponentFilePin) -> String {
            let path = pin.root.appending(path: pin.name ?? name).path
            return path.debugDescription + " (\(pin.size) B, v\(pin.version ?? pin.identity))"
        }
        if let source { details.append(describe(source)) }
        if let content {
            switch content.source {
            case .external(let input): details.append(describe(input))
            case .managed(_, let doc): details.append("Document " + doc.name.debugDescription + " · " + doc.digest)
            case .staged(_, let digest): details.append(content.name.debugDescription + " (\(content.size) B, SHA-256 \(digest))")
            }
        }
        var path = pin.root.appending(path: action == "delete" ? Self.recovery(id) : name).path
        if action == "create", content == nil { path += "/" }
        details.append(path.debugDescription)
        return details.joined(separator: " → ")
    }

    static func recovery(_ id: UUID) -> String { ".aides-recovery-" + id.uuidString }
}

struct FileSavePlan {
    let steps: [FileSaveStep]
    let report: CJ

    static func make(_ request: HostRequest, preview: Bool = false) async throws -> Self {
        let scope = try await HostFiles.scope(request)
        guard request.capability == "file", var fields = request.input.objectValue else { throw ComponentAdapterError.denied }
        if request.binding.entry == "nextcloud" {
            guard !preview, request.action == "create", Set(fields.keys) == ["directory", "handle", "name"]
            else { throw ComponentAdapterError.denied }
        }
        fields.removeValue(forKey: "resource")
        let action = preview ? fields.removeValue(forKey: "action")?.stringValue ?? "" : request.action
        guard ["create","move","update","delete"].contains(action) else { throw ComponentAdapterError.invalid }
        let items: [CJ]
        if let batch = fields.removeValue(forKey: "items") {
            guard fields.isEmpty, let array = batch.arrayValue else { throw ComponentAdapterError.invalid }
            items = array
        } else { items = [.object(fields)] }
        return try await evaluate(request, scope: scope, action: action, items: items, preview: preview)
    }

    /// Reuse the exact preflight for derived names without replacing the
    /// invocation, its caller, or the approval payload.
    static func previewMoves(_ items: [CJ], request: HostRequest, scope: HostFileScope) async throws -> CJ {
        try await evaluate(request, scope: scope, action: "move", items: items, preview: true).report
    }

    private static func evaluate(_ request: HostRequest, scope: HostFileScope, action: String,
                                 items: [CJ], preview: Bool) async throws -> Self {
        guard (1...32).contains(items.count), action != "delete" || items.count == 1 else { throw ComponentAdapterError.limit }
        var steps = [FileSaveStep](), names = [String](), statuses = [String](), seen = [String:Int]()
        let output = request.operation["output"]?["properties"]?["items"]?["items"]
        let label = preview && request.profile == "plan" ? output?["properties"]?["source"] : nil
        var sources = [Int:CJ]()
        var size = 0
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            do {
                let step = try await FileSaveStep.resolve(item, action: action, request: request, scope: scope)
                size += step.content?.size ?? 0
                guard size <= 256 << 20 else { throw ComponentAdapterError.limit }
                var duplicate = false
                for key in Set([step.key, step.sourceKey].compactMap({ $0 })) {
                    if let previous = seen[key] {
                        duplicate = true
                        statuses[previous] = "conflict"
                    } else { seen[key] = index }
                }
                if duplicate && !preview { throw ComponentAdapterError.conflict }
                steps.append(step)
                sources[index] = FileSaveHost.displayName(step.source?.name ?? step.content?.name, schema: label)
                names.append(step.name)
                statuses.append(duplicate ? "conflict" : "ready")
            } catch let error as ComponentAdapterError where preview {
                // Never reflect an invalid path in an error row. An occupied
                // destination may still have an independently authorized source.
                let name = item["name"]?.stringValue ?? ""
                names.append((try? ComponentFilePin.validate(name)) == nil ? "" : name)
                if label != nil, error == .conflict || error == .unavailable,
                   action == "move" || action == "create",
                   let handle = item["handle"]?.stringValue,
                   let file = try? await HostFileVault.shared.resolve(handle, scope: scope,
                       action: action == "move" ? "move" : "read"),
                   case .external(let pin) = file.source, let leaf = pin.name,
                   (try? pin.withParent { _ in }) != nil {
                    sources[index] = FileSaveHost.displayName(leaf, schema: label)
                }
                switch error {
                case .limit: statuses.append("limit")
                case .invalid: statuses.append("invalid")
                case .unavailable: statuses.append("copyOnly")
                case .denied: statuses.append("denied")
                default: statuses.append("conflict")
                }
            }
        }
        try await request.check()
        let rows = statuses.indices.map { index -> CJ in
            var row: [String:CJ] = ["index":.int(index), "name":.string(names[index]), "status":.string(statuses[index])]
            row["source"] = sources[index]
            return .object(row)
        }
        return Self(steps: steps, report: .object(["items":.array(rows)]))
    }
}
