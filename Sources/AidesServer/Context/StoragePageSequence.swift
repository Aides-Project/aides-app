import AidesCore
import Foundation

extension RecordRestriction {
    /// This is optional capability for the current child job, never a
    /// background page fetch. Reject filters, explicit columns, changed
    /// versions, partial responses and offsets outside the fixed ceiling.
    func continuation(_ receipt: VerifiedEvidence.Read, result: CJ) throws -> CJ? {
        guard receipt.target == target, offset == 0, limit <= Self.maximumRows / 2,
              receipt.outcome == .hit, receipt.points.count == 1,
              try receipt.isFirstPage(limit: limit),
              result["revision"] == .int(revision), result["partial"] == .bool(true),
              let total = result["total"]?.intValue, total > limit,
              let rows = result["items"]?.arrayValue, rows.count == limit else { return nil }
        let ids = Set(rows.compactMap { $0["id"]?.stringValue })
        guard !ids.contains(""), ids.count == rows.count else { return nil }
        return .object(["offset": .int(limit), "limit": .int(limit)])
    }
}
