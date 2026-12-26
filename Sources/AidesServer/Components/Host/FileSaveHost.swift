import AidesCore
import Foundation

enum FileSaveHost {
    #if DEBUG
    @TaskLocal static var failure: (@Sendable (Int, String) throws -> Void)?
    #endif

    /// A new connector may opt in to a display label. Never copy a path,
    /// token or caller-supplied metadata into this field on an open schema.
    static func displayName(_ name: String?, schema: CJ?) -> CJ? {
        guard let name, let schema, schema["type"] == .string("string"), schema["format"] == nil,
              (try? ComponentFilePin.validate(name)) != nil,
              (try? ComponentSchema.check(.string(name), schema)) != nil else { return nil }
        return .string(name)
    }

    static func compare(_ request: HostRequest, scope: HostFileScope) async throws -> CJ {
        guard let a = request.input["handle"]?.stringValue, let b = request.input["other"]?.stringValue,
              Set(request.input.objectValue?.keys.map { $0 } ?? []).isSubset(of: ["handle","other","resource"]) else {
            throw ComponentAdapterError.invalid
        }
        let left = try await HostFileVault.shared.resolve(a, scope: scope, action: "read")
        let right = try await HostFileVault.shared.resolve(b, scope: scope, action: "read")
        guard left.size <= 1 << 30, right.size <= 1 << 30 else { throw ComponentAdapterError.limit }
        var equal = left.size == right.size, offset = 0
        while equal && offset < left.size {
            let range = offset..<min(offset + (256 << 10), left.size)
            let first = try await HostFiles.readRange(request, handle: a, range: range)
            let second = try await HostFiles.readRange(request, handle: b, range: range)
            equal = first == second
            offset = range.upperBound
        }
        for token in [a,b] {
            _ = try await HostFiles.stream(request, handle: token, limit: 0, range: 0..<0) { _ in }
        }
        let fields = request.operation["output"]?["properties"]
        var result: [String:CJ] = ["equal":.bool(equal)]
        result["source"] = displayName(left.name, schema: fields?["source"])
        result["otherName"] = displayName(right.name, schema: fields?["otherName"])
        return .object(result)
    }

    private static func result(_ id: UUID, _ items: [CJ]) -> CJ {
        .object(["receipt":.id(id), "items":.array(items)])
    }

    /// Private evidence stays inside the existing gateway receipt. The proof is
    /// durable before rename and deliberately does not contain a path or token.
    private static func record(_ request: HostRequest, scope: String, items: [CJ], proof: CJ? = nil) async throws {
        try await request.check()
        try await request.store.update { state in
            guard var row = state.components.receipts[request.id]?.objectValue,
                  row["status"] == .string("dispatching"), row["device"]?.uuid == request.device,
                  row["binding"]?.uuid == request.binding.id, row["generation"]?.uuid == request.binding.generation,
                  row["version"]?.intValue == request.binding.version else { throw ComponentAdapterError.denied }
            if [DriveUse.view, "nextcloud"].contains(request.binding.entry) ||
                GoogleOfficeFile(rawValue:request.binding.entry) != nil {
                // No provider operation can reopen a local write. A per-step
                // status suffices for interruption handling. Never journal a
                // provider-derived filename, digest or filesystem stamp.
                row["fileJournal"] = DriveUse.saveJournal(items)
            } else {
                row["fileJournal"] = .object(["scope":.string(scope), "items":.array(items), "proof":proof ?? .null])
            }
            state.components.receipts[request.id] = .object(row)
        }
    }

    static func receipt(_ request: HostRequest, scope: HostFileScope) async throws -> CJ {
        let state = await request.store.snapshot()
        guard let id = request.input["receipt"]?.uuid, let row = state.components.receipts[id],
              row["device"]?.uuid == request.device, row["binding"]?.uuid == request.binding.id,
              let journal = row["fileJournal"], journal["scope"] == .string(try TaskBasis.fingerprint(scope)),
              var items = journal["items"]?.arrayValue else { throw ComponentAdapterError.denied }
        // A crash between rename and recording completion is reconcilable
        // only when the live, granted directory still contains our exact inode.
        if let proof = journal["proof"], let index = proof["index"]?.intValue, items.indices.contains(index),
           let role = proof["role"]?.stringValue, let grant = try HostFileSelection.grants(request.settings)[role],
           let leaf = proof["name"]?.stringValue, let expected = proof["stamp"]?.stringValue,
           var item = items[index].objectValue, item["status"] == .string("unknown") {
            let matches = try? ChatAttachmentFiles.withDirectory(in: grant.pin.root) { fd in
                try ComponentFilePin.directoryID(fd) == grant.pin.identity &&
                    FileSaveDisk.stamp(FileSaveDisk.info(fd, leaf)) == expected
            }
            if matches == true {
                item["status"] = .string("ok")
                items[index] = .object(item)
            }
        }
        try await request.check()
        return result(id, items)
    }

    static func execute(_ request: HostRequest) async throws -> CJ {
        let scope = try await HostFiles.scope(request)
        let key = try TaskBasis.fingerprint(scope)
        let plan = try await FileSavePlan.make(request)
        guard let schema = request.operation["output"] else { throw ComponentAdapterError.invalid }
        func row(_ index: Int, _ status: String, digest: String? = nil) -> CJ {
            var fields: [String:CJ] = ["index":.int(index), "name":.string(plan.steps[index].name), "status":.string(status)]
            fields["digest"] = digest.map(CJ.string)
            return .object(fields)
        }
        // Reject an incompatible connector before the first side effect.
        let projected = plan.steps.indices.map { i in
            row(i, "ok", digest: plan.steps[i].content == nil ? nil : String(repeating: "0", count: 64))
        }
        try ComponentSchema.check(result(request.id, projected), schema)
        var items = plan.steps.indices.map { row($0, "pending") }
        try await record(request, scope: key, items: items)
        for (i, step) in plan.steps.enumerated() {
            var draft: FileSaveDisk.Draft?
            defer { draft?.discard() }
            var digest: String?, stamp: String?
            if let token = step.token, let content = step.content {
                let file = try await HostFiles.withTarget(request, handle: step.target, action: step.targetAction) { fd, _ in
                    try FileSaveDisk.Draft(parent: fd)
                }
                draft = file
                let hash = try await HostFiles.stream(request, handle: token, limit: 256 << 20) { data in
                    #if DEBUG
                    try failure?(i, "write")
                    #endif
                    try file.write(data)
                }
                digest = hash
                stamp = try file.verify(size: content.size, digest: hash)
            } else if let source = step.source {
                stamp = try FileSaveDisk.checked {
                    try source.withParent { try FileSaveDisk.stamp(FileSaveDisk.info($0, source.name ?? "")) }
                }
            }
            let name = step.action == "delete" ? FileSaveStep.recovery(request.id) : step.name
            let proof = stamp.map { value in
                CJ.object(["index":.int(i), "name":.string(name), "stamp":.string(value),
                           "role":.string(step.targetAction == "create" ? "output" : "source")])
            }
            items[i] = row(i, "unknown", digest: digest)
            try await record(request, scope: key, items: items, proof: proof)
            // Re-resolve the full dependency chain after streaming and after
            // the journal write, then reopen the live target at commit time.
            let current = try await FileSaveStep.resolve(step.raw, action: step.action, request: request, scope: scope)
            let finished = draft, verified = stamp
            try await HostFiles.withTarget(request, handle: current.target, action: current.targetAction) { fd, _ in
                if let finished, let verified {
                    try finished.install(parent: fd, name: name, verified: verified, replacing: current.source)
                } else if let source = current.source {
                    try FileSaveDisk.move(source, to: fd, name: name, recovery: current.action == "delete")
                } else {
                    try FileSaveDisk.mkdir(fd, name: name)
                }
            }
            #if DEBUG
            try failure?(i, "installed")
            #endif
            items[i] = row(i, "ok", digest: digest)
            try await record(request, scope: key, items: items)
        }
        return result(request.id, items)
    }
}
