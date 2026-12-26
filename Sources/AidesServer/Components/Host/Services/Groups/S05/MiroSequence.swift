import AidesCore
import Foundation

/// A position patch cannot change content, size, style or parent. Its local
/// target follows from the current item origin and the approved board delta.
struct MiroPatch: Sendable, Equatable {
    let move: MiroMove
    let resource: String
    let boardVersion: String
    let path: [String]
    let body: CJ

    init(_ scope: MiroScope, index: Int, current: CJ) throws {
        guard scope.operation == "move", scope.moves.indices.contains(index)
        else { throw ComponentAdapterError.denied }
        let move = scope.moves[index]
        let relative = move.frame == "canvas" ? "canvas_center" : "parent_top_left"
        guard current["id"] == .string(move.id), current["frame"] == .string(move.frame),
              current["version"] == .string(move.version), try MiroPoint(current) == move.from,
              current["editable"] == .bool(true), current["locked"] == .bool(false),
              current["relativeTo"] == .string(relative), current["origin"] == .string("center"),
              case .number(let x) = current["localX"], case .number(let y) = current["localY"],
              move.frame != "canvas" || (x == move.from.x && y == move.from.y)
        else { throw ComponentAdapterError.conflict }
        let local = try MiroPoint(x: move.to.x - (move.from.x - x), y: move.to.y - (move.from.y - y))
        self.move = move
        resource = scope.resource
        boardVersion = try MiroScope.version(scope.input["boardVersion"])
        path = scope.path + ["items",move.id]
        body = .object(["position":.object(["x":.number(local.x),"y":.number(local.y),
                                            "origin":.string("center"),"relativeTo":.string(relative)])])
    }
}

/// Lives in one ServiceSession, shared across its copies. Reservation is
/// irreversible. A failed dispatch or missing read-back seals the sequence.
struct MiroSequence: Sendable {
    private var next = 0
    private var pending: MiroPatch?
    private var acknowledged = false
    private var approved: CJ?

    mutating func begin(_ patch: MiroPatch, approved input: CJ) throws {
        let rows = try MiroMove.decode(input)
        guard pending == nil, approved == nil || approved == input, rows.indices.contains(next), rows[next] == patch.move,
              input["resource"] == .string(patch.resource), input["boardVersion"] == .string(patch.boardVersion)
        else { throw ComponentAdapterError.denied }
        approved = input
        pending = patch
        next += 1
    }

    mutating func acknowledge(_ patch: MiroPatch, id: CJ?) throws {
        guard !acknowledged, pending == patch, id == .string(patch.move.id) else {
            throw ComponentAdapterError.unknown
        }
        acknowledged = true
    }

    mutating func confirm(_ patch: MiroPatch, readback: CJ) throws {
        guard acknowledged, patch == pending, readback["id"] == .string(patch.move.id),
              readback["frame"] == .string(patch.move.frame), try MiroPoint(readback) == patch.move.to,
              readback["version"] != .string(patch.move.version),
              (try? MiroScope.version(readback["version"])) != nil
        else { throw ComponentAdapterError.unknown }
        pending = nil
        acknowledged = false
    }
}
