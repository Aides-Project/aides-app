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
