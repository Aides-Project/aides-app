import AidesCore
import Foundation

extension RecordRestriction {
    /// This is optional capability for the current child job, never a
    /// background page fetch. Reject filters, explicit columns, changed
    /// versions and incomplete pages. Only a continuing grant can move
    /// beyond the first hundred records.
    func continuation(_ receipt: VerifiedEvidence.Read, result: CJ, continuing: Bool = false) throws -> CJ? {
        let end = offset + limit
        guard receipt.target == target, Self.validCursor(offset: end, limit: limit),
              continuing || (offset == 0 && limit <= Self.legacyEnd / 2),
              receipt.outcome == .hit, receipt.points.count == 1,
              try receipt.isPage(offset: offset, limit: limit),
              result["revision"] == .int(revision), result["partial"] == .bool(true),
              let total = result["total"]?.intValue, total > end,
              let rows = result["items"]?.arrayValue, rows.count == limit else { return nil }
        let ids = Set(rows.compactMap { $0["id"]?.stringValue })
        guard !ids.contains(""), ids.count == rows.count else { return nil }
        return Self.nextPage(end: end, limit: limit)
    }

    private static func nextPage(end: Int, limit: Int) -> CJ {
        .object(["offset": .int(end), "limit": .int(limit)])
    }

    static func validCursor(offset: Int, limit: Int?) -> Bool {
        guard let limit else { return (1..<legacyEnd).contains(offset) }
        return (1...maximumRows).contains(limit) && (1...(maximumPosition - limit)).contains(offset)
    }

    /// Only a checked host receipt with a cursor from the original raw rows
    /// can authorize another page. Rebind its size and position to the exact
    /// saved projection. Neither a quoted offset nor a visible partial flag
    /// alone can become a cursor after relaunch.
    static func continuedPage(_ receipt: VerifiedEvidence.Read, projection: String, revision: Int) throws -> CJ? {
        guard let end = receipt.nextTeamOffset else { return nil }
        guard receipt.outcome == .hit, receipt.points.count == 1, let point = receipt.points.first,
              point == VerifiedEvidence.Point(point.location, projection),
              let result = try? JSONDecoder().decode(CJ.self, from: Data(projection.utf8)),
              result["revision"] == .int(revision), result["partial"] == .bool(true),
              let total = result["total"]?.intValue, total > end,
              let applied = result["applied"], applied["filtered"] == .bool(false),
              let offset = applied["offset"]?.intValue, let limit = applied["limit"]?.intValue,
              validCursor(offset: end, limit: receipt.nextTeamLimit),
              (0..<end).contains(offset), limit == end - offset,
              receipt.nextTeamLimit == nil || receipt.nextTeamLimit == limit,
              (result["items"]?.arrayValue?.count ?? result["count"]?.intValue) == limit,
              try receipt.isPage(offset: offset, limit: limit)
        else { throw CheckpointError() }
        // A restored assignment may already have spent the older clipped
        // cursor. Preserve its exact lookup fingerprint.
        return nextPage(end: end, limit: receipt.nextTeamLimit ?? min(limit, legacyEnd - end))
    }
}
