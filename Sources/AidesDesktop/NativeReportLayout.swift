import AidesCore
import SwiftUI

/// Keep related facts and actions together, without truncating the last field.
struct NativeReportLine<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) { content }.fixedSize()
            VStack(alignment: .leading, spacing: 6) { content }
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

enum NativeReportLabel {
    @MainActor static func options(_ rows: [ComponentJSON]) -> [DesktopOption<String>] {
        let counts = Dictionary(grouping: rows, by: { $0.text("title") })
        return rows.map { row in
            let title = row.text("title")
            let name = Self.name(title, id: row.fieldID, duplicates: (counts[title]?.count ?? 0) > 1)
            return DesktopOption(row.fieldID, name)
        }
    }

    /// A resource ID can be the only name. Use it also for ambiguous choices,
    /// while keeping the picker selection keyed by the original ID.
    static func name(_ title: String, id: String, duplicates: Bool) -> String {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title != id else { return id }
        return duplicates ? "\(title) (\(id))" : title
    }
}

extension ComponentClient {
    /// Prefer the workspace's alias and disambiguation. Older hosts may lack
    /// this table. In that case retain a short reference for unverified names.
    func reportAccount(_ account: ComponentJSON) -> String {
        let name = accountLabel(account)
        let id = account.fieldID
        let peers = connections.filter { $0.fieldID != id && $0["entry"] == account["entry"] }
        let duplicate = peers.contains { accountLabel($0) == name }
        let fallback = catalog?["accountAccess"]?[id]?["label"]?.stringValue == nil
        let short = String(id.prefix(8))
        let code = peers.contains { $0.fieldID.hasPrefix(short) } ? id : short
        guard name != id && !name.isEmpty else { return code }
        return NativeReportLabel.name(name, id: code, duplicates: duplicate || fallback)
    }
}
