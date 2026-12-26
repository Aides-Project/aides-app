import AidesCore
import Foundation

struct AnalyticsChoice: Identifiable, Equatable {
    let page: ComponentJSON
    let connector: ComponentJSON
    let resource: String
    let label: String
    let accountExpiry: Int?
    var id: String { (page["id"]?.stringValue ?? "") + "/" + resource }
    var source: String { connector["entry"]?.stringValue ?? "" }
    var selection: ComponentJSON {
        .object(["binding": page["id"] ?? .null, "version": page["version"] ?? .null, "resource": .string(resource)])
    }
}

/// Never trust a longer server timeout over a page or source selected on
/// this client. Keep the deadline with the display through the final render.
struct AnalyticsComparisonDisplay {
    private let value: ComponentJSON
    let expires: Date

    init?(_ reply: ComponentJSON, selected: [AnalyticsChoice], now: Date = .now) {
        guard let columns = reply["columns"]?.objectValue, !columns.isEmpty,
              columns.count == selected.count else { return nil }
        var deadline = now.addingTimeInterval(300)
        var containsData = false
        for (source, row) in columns {
            guard let choice = selected.first(where: { $0.source == source }) else { return nil }
            // A failed source can only contribute a fixed, non-identifying
            // status. Never allow an unavailable envelope to carry a report.
            if row.objectValue?.count == 1, let status = row["status"]?.stringValue,
               ["denied", "offline", "rateLimited", "unavailable", "invalid"].contains(status) { continue }
            guard row["source"] == .string(source), row["binding"] == choice.page["id"],
                  row["pageVersion"] == choice.page["version"],
                  row["connectorVersion"] == choice.connector["version"],
                  row["resource"]?.stringValue?.utf8.elementsEqual(choice.resource.utf8) == true else { return nil }
            containsData = true
            for binding in [choice.page, choice.connector] {
                if let limit = binding["expires"] {
                    guard let seconds = limit.intValue else { return nil }
                    deadline = min(deadline, Date(timeIntervalSince1970: Double(seconds)))
                }
            }
            if let account = choice.accountExpiry {
                deadline = min(deadline, Date(timeIntervalSince1970: Double(account)))
            }
        }
        if containsData {
            guard reply["status"] != .string("unavailable"), let seconds = reply["expires"]?.intValue else { return nil }
            deadline = min(deadline, Date(timeIntervalSince1970: Double(seconds)))
            value = reply
        } else {
            guard reply["status"] == .string("unavailable") else { return nil }
            value = .object(["status": .string("unavailable"), "columns": .object(columns)])
        }
        guard deadline > now else { return nil }
        expires = deadline
    }

    func visible(at now: Date) -> ComponentJSON? {
        now < expires ? value : nil
    }
}
