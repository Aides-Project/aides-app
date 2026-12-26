import AidesCore
import Foundation

/// Never retain the CRM response. Only the typed, bounded aggregate may
/// survive until the earlier of its original deadline and access expiry.
struct HubSpotTileReceipt: Equatable {
    enum Value: Equatable {
        case count(Int, partial: Bool)
        case unknown
        case login
    }

    let value: Value
    let asOf: Date
    let deadline: Date

    init?(_ data: ComponentJSON, portal: String, accessDeadline: Date, now: Date = .now) {
        guard portal.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil,
              let stamp = data["asOf"]?.stringValue, let date = try? Date(stamp, strategy: .iso8601),
              stamp == date.ISO8601Format(), date <= now,
              let status = data["status"]?.stringValue, let rows = data["items"]?.arrayValue else { return nil }
        let header: [String: ComponentJSON] = [
            "source": .string("HubSpot"), "resource": .string(portal), "page": .number(1),
            "status": .string(status), "asOf": .string(stamp)
        ]
        var shape = header
        shape["summary"] = .array([.object(header)])
        shape["items"] = .array(rows)
        guard data == .object(shape) else { return nil }
        switch status {
        case "ok", "partial":
            guard let count = rows.first?["count"]?.intValue, (0...100).contains(count),
                  rows == [.object(["count": .number(Double(count))])] else { return nil }
            value = .count(count, partial: status == "partial")
        case "unknown" where rows.isEmpty: value = .unknown
        case "login" where rows.isEmpty: value = .login
        default: return nil
        }
        asOf = date
        deadline = min(accessDeadline, date.addingTimeInterval(60))
        guard now < deadline else { return nil }
    }

    func current(at now: Date) -> Bool { asOf <= now && now < deadline }
}
