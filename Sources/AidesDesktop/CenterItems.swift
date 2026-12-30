import AidesCore
import Foundation

func ccText(_ english: String, _ chinese: String) -> String {
    DesktopLocalization.shared.language.resolved == .simplifiedChinese ? chinese : english
}

func ccCategory(_ key: String) -> String {
    switch key {
    case "productivity": ccText("Productivity", "效率工具")
    case "knowledge": ccText("Knowledge & Learning", "知识与学习")
    case "developer": ccText("Developer Tools", "开发工具")
    case "finance": ccText("Finance", "财务管理")
    default: key
    }
}

/// Keep a local installation identifiable even if its recommendation disappears.
/// A display record alone is never sufficient to create a row.
struct CenterItem: Identifiable {
    let entry: ComponentJSON?
    let installation: ComponentJSON?
    let copy: ComponentJSON?
    let update: ComponentJSON?
    let status: String
    let memberNames: [String]

    var id: String {
        if let installation { return "installed-" + installation.fieldID }
        return "official-" + String(entry?["repositoryID"]?.intValue ?? 0) + "-" + shortID
    }
    var shortID: String { entry?.fieldID ?? installation?["manifest"]?.fieldID ?? "" }
    var version: String { installation?["manifest"]?.text("version") ?? entry?.text("version") ?? "" }
    var category: String { ccCategory(entry?.text("category") ?? "") }
    var name: String {
        if let copy, !copy.text("name").isEmpty { return copy.text("name") }
        return installation?.componentName ?? entry?.fieldName ?? shortID
    }
    var summary: String {
        if let copy, !copy.text("summary").isEmpty { return copy.text("summary") }
        return installation?.componentSummary ?? entry?.text("description") ?? ""
    }
    @MainActor var symbol: String? { (installation ?? entry)?.componentSymbol }
    var needsUpdate: Bool {
        guard let installation, !installation.isRetiredInstallation, entry != nil else { return false }
        return status == "available"
    }
    var actionable: Bool { installation != nil || status == "installable" }
    var managementTitle: String {
        guard let installation, installation.acceptsNewBindings, installation["manifest"] != nil,
              UUID(uuidString: installation.text("generation")) != nil,
              installation["memberAreas"]?.arrayValue?.isEmpty == true else { return ccText("Manage", "管理") }
        return ccText("Enable in Area", "在领域中启用")
    }

    var actionTitle: String {
        if needsUpdate { return ccText("Review update", "复核更新") }
        if installation != nil { return managementTitle }
        return actionable ? ccText("Download and Install", "下载并安装") : ccText("Details", "详情")
    }

    func matches(_ query: String) -> Bool {
        let phrases = [name, summary, shortID, category, entry?.text("category"), entry?.fieldName,
                       entry?.text("description"), copy?.text("englishName"), installation?.componentName,
                       installation?.componentSummary].compactMap { $0 } + (copy?.strings("keywords") ?? [])
        let text = phrases.joined(separator: " ")
        return query.split(whereSeparator: { $0.isWhitespace }).allSatisfy { text.localizedStandardContains(String($0)) }
    }
}

extension CenterModel {
    private func item(_ entry: ComponentJSON?, _ package: ComponentJSON?) -> CenterItem {
        let status: String
        if let entry, let catalog, let device = workspace.deviceID, let revision = client.revision,
           client.supportsMembership, let review = try? OfficialReview(index: catalog,
             target: OfficialInstallRequest(id: entry.fieldID), device: device,
             installations: client.installations, revision: revision) {
            status = review.status
        } else { status = "unavailable" }
        let record = entry.flatMap { row in media.index?.items("entries").first { $0.fieldID == row.fieldID } }
        let update = package.flatMap { instance in
            notices.first { $0.text("installation") == instance.fieldID && instance.acceptsOfficialUpdates }
        }
        let members = Set(package?.strings("memberAreas") ?? [])
        let names = workspace.state.areas.filter { members.contains($0.id.uuidString) }.map(\.name)
        return CenterItem(entry: entry, installation: package, copy: record, update: update,
                          status: status, memberNames: names)
    }

    private func matches(_ entry: ComponentJSON, _ package: ComponentJSON) -> Bool {
        guard let target = OfficialInstallRequest.installed(package), target.id == entry.fieldID,
              target.repositoryID == entry["repositoryID"]?.intValue,
              entry["ownerID"]?.intValue == 368857922,
              entry.text("repository") == "Aides-Project/comp-" + target.id,
              package.text("repository") == entry.text("repository") else { return false }
        return true
    }

    var entries: [CenterItem] {
        (catalog?.items("entries") ?? []).map { row in
            let instances = client.installations.filter { matches(row, $0) }
            return item(row, instances.count == 1 ? instances.first : nil)
        }
    }

    var installed: [CenterItem] {
        client.installations.map { package in
            let row = catalog?.items("entries").first { matches($0, package) }
            return item(row, package)
        }.sorted { a, b in
            if a.needsUpdate != b.needsUpdate { return a.needsUpdate }
            return a.shortID < b.shortID
        }
    }
    /// Catalog rows describe the offer. Installed and update rows describe
    /// an actual generation and must never borrow the current offer's image.
    func artworkEntry(for item: CenterItem) -> ComponentJSON? {
        guard page == .installed || page == .updates else { return item.entry }
        guard let installation = item.installation else { return nil }
        return media.entry(for: installation)
    }

    var updates: [CenterItem] { installed.filter(\.needsUpdate) }

    var categories: [String] {
        let present = Set(catalog?.items("entries").map { $0.text("category") } ?? [])
        return ["productivity", "knowledge", "developer", "finance"].filter(present.contains)
    }

    private var discoverable: [CenterItem] {
        guard let layout = media.layout else { return [] }
        let ids = Set(layout.items("entries").map(\.fieldID))
        return entries.filter {
            ids.contains($0.shortID) && $0.copy != nil && !["blocked", "incompatible", "unavailable"].contains($0.status)
        }
    }

    var feature: ComponentJSON? {
        let ids = Set(discoverable.map(\.shortID))
        return media.layout?.items("features").first { ids.contains($0.fieldID) }
    }

    var topics: [ComponentJSON] {
        let ids = Set(discoverable.map(\.shortID))
        return (media.layout?.items("topics") ?? []).compactMap { topic in
            var seen = Set<String>()
            let members = topic.strings("members").filter { ids.contains($0) && seen.insert($0).inserted }
            guard !members.isEmpty else { return nil }
            return topic.updating("members", .array(members.map(ComponentJSON.string)))
                .updating("imageID", .string(members.contains(topic.text("imageID")) ? topic.text("imageID") : members[0]))
        }
    }

    var daily: [CenterItem] {
        let choices = discoverable
        guard !choices.isEmpty else {
            // Until the next Discover visit, retain even the original row text
            // and heights. Current artwork may still arrive in its fixed slot.
            return entries.prefix(6).map {
                CenterItem(entry: $0.entry, installation: $0.installation, copy: nil,
                           update: $0.update, status: $0.status, memberNames: $0.memberNames)
            }
        }
        var seen = Set<String>()
        let order = (media.layout?.strings("daily") ?? []) + choices.map(\.shortID)
        return Array(order.compactMap { id -> CenterItem? in
            guard seen.insert(id).inserted else { return nil }
            return choices.first { $0.shortID == id }
        }.prefix(6))
    }

    var results: [CenterItem] {
        let rows = entries
        switch page {
        case .category(let category): return rows.filter { $0.entry?.text("category") == category }
        case .topic(let id):
            let ids = topics.first { $0.fieldID == id }?.strings("members") ?? []
            return ids.compactMap { key in rows.first { $0.shortID == key } }
        case .search(let text): return rows.filter { $0.matches(text) }
        default: return rows
        }
    }
}
