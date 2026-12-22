import AidesCore
import Foundation

/// The rules are read-only projections over authorized external originals.
/// A later move must resolve its own input and receive separate approval.
enum FileRuleHost {
    struct Selection {
        let handle: String
        let name: String
        let size: Int
    }

    static func select(_ request: HostRequest, scope: HostFileScope, action: String,
                       minimum: Int) async throws -> [Selection] {
        guard let inputs = request.input["handles"]?.arrayValue else { throw ComponentAdapterError.invalid }
        guard (minimum...32).contains(inputs.count) else { throw ComponentAdapterError.limit }
        var selected = [Selection](), seen = Set<String>()
        for input in inputs {
            try await request.check()
            guard let token = input.stringValue else { throw ComponentAdapterError.invalid }
            let file = try await HostFileVault.shared.resolve(token, scope: scope, action: action)
            guard case .external(let pin) = file.source, let name = pin.name, let version = pin.version else {
                throw ComponentAdapterError.denied
            }
            try FileSaveDisk.checked { try pin.withParent { _ in } }
            // Re-listing the same object mints a different token.
            guard seen.insert(version).inserted else { throw ComponentAdapterError.invalid }
            selected.append(.init(handle: token, name: name, size: pin.size))
        }
        return selected
    }

    static func rename(_ request: HostRequest, scope: HostFileScope) async throws -> CJ {
        guard let fields = request.input.objectValue,
              Set(fields.keys).isSubset(of: ["handles","directory","prefix","suffix","start","resource"]),
              let directory = fields["directory"]?.stringValue,
              let prefix = fields["prefix"]?.stringValue, let suffix = fields["suffix"]?.stringValue,
              let start = fields["start"]?.intValue, (0...9999).contains(start),
              prefix.utf8.count + suffix.utf8.count <= 180,
              !(prefix + suffix).unicodeScalars.contains(where: {
                  "/:\\".unicodeScalars.contains($0) || CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
              }) else { throw ComponentAdapterError.invalid }
        let target = try await HostFileVault.shared.resolve(directory, scope: scope, action: "create")
        guard case .external(let pin) = target.source, pin.name == nil else { throw ComponentAdapterError.denied }
        let selected = try await select(request, scope: scope, action: "move", minimum: 1)
        let moves = selected.enumerated().map { index, item in
            let original = item.name as NSString
            let ext = original.pathExtension
            let stem = start == 0 ? (ext.isEmpty ? item.name : original.deletingPathExtension)
                                  : String(format: "%03d", start + index)
            let name = prefix + stem + suffix + (ext.isEmpty ? "" : "." + ext)
            return CJ.object(["handle": .string(item.handle), "directory": .string(directory), "name": .string(name)])
        }
        let report = try await FileSavePlan.previewMoves(moves, request: request, scope: scope)
        guard let items = report["items"]?.arrayValue, items.count == selected.count else {
            throw ComponentAdapterError.failed
        }
        let rows = try items.enumerated().map { index, item in
            guard var row = item.objectValue else { throw ComponentAdapterError.failed }
            row["source"] = .string(selected[index].name)
            return CJ.object(row)
        }
        var output: [String: CJ] = ["items": .array(rows)]
        if rows.allSatisfy({ $0["status"] == .string("ready") }) {
            output["proposals"] = .array(moves)
        }
        return .object(output)
    }
}

extension FileRuleHost {
    private static let digestBudget = 256 << 20

    static func duplicates(_ request: HostRequest, scope: HostFileScope) async throws -> CJ {
        guard let fields = request.input.objectValue, Set(fields.keys).isSubset(of: ["handles","resource"]) else {
            throw ComponentAdapterError.invalid
        }
        let files = try await select(request, scope: scope, action: "read", minimum: 2)
        var rows: [[String: CJ]] = files.map {
            ["name": .string($0.name), "size": .int($0.size), "status": .string("uniqueSize")]
        }
        // Admit or skip each size bucket as a whole. Do not read bytes for
        // singletons, even if the caller provided read permission.
        let sizes = Dictionary(grouping: files.indices, by: { files[$0].size })
        var remaining = digestBudget, next = 1
        for size in sizes.keys.sorted() {
            guard let indices = sizes[size], indices.count > 1 else { continue }
            guard size <= remaining / indices.count else {
                for i in indices { rows[i]["status"] = .string("limit") }
                continue
            }
            remaining -= size * indices.count
            var byDigest = [String: [Int]]()
            for i in indices {
                let digest = try await HostFiles.stream(request, handle: files[i].handle, limit: size) { _ in }
                rows[i]["digest"] = .string(digest)
                rows[i]["status"] = .string("different")
                byDigest[digest, default: []].append(i)
            }
            for digest in byDigest.keys.sorted() {
                guard let matches = byDigest[digest], matches.count > 1 else { continue }
                var representatives = [Int]()
                for i in matches {
                    var matched = false
                    for j in representatives {
                        guard try await equal(files[i], files[j], request: request) else { continue }
                        if rows[j]["group"] == nil {
                            rows[j]["group"] = .int(next)
                            rows[j]["status"] = .string("verified")
                            next += 1
                        }
                        rows[i]["group"] = rows[j]["group"]
                        rows[i]["status"] = .string("verified")
                        matched = true
                        break
                    }
                    if !matched { representatives.append(i) }
                }
            }
        }
        // Revalidate the entire selection, including skipped sizes and any
        // originals completed before a later, longer comparison.
        _ = try await select(request, scope: scope, action: "read", minimum: 2)
        return .object(["items": .array(rows.map(CJ.object))])
    }

    private static func equal(_ lhs: Selection, _ rhs: Selection, request: HostRequest) async throws -> Bool {
        guard lhs.size == rhs.size else { return false }
        for offset in stride(from: 0, to: lhs.size, by: 256 << 10) {
            let range = offset..<min(offset + (256 << 10), lhs.size)
            let left = try await HostFiles.readRange(request, handle: lhs.handle, range: range)
            let right = try await HostFiles.readRange(request, handle: rhs.handle, range: range)
            if left != right { return false }
        }
        return true
    }
}
