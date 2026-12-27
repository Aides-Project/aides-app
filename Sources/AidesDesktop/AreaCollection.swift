import AidesCore
import Foundation

struct AreaCollectionDraft {
    var name = ""
    private(set) var isEditing = false

    var tooLong: Bool { name.trimmed.count > 120 || name.trimmed.utf8.count > 480 }
    var title: String? {
        guard isEditing, !name.trimmed.isEmpty, !tooLong else { return nil }
        return name.trimmed
    }

    mutating func begin() { isEditing = true }
    mutating func cancel() { self = Self() }

    mutating func created(_ title: String) {
        if self.title == title { cancel() }
    }
}

/// Use only the Area's catalog. A document copy belongs to a dataset, never
/// to a same-named dataset or to the connector's projected documents.
struct AreaCollection: Identifiable {
    let dataset: ComponentJSON
    let title: String
    let manager: ComponentJSON?
    let copies: [ComponentJSON]
    var id: String { dataset.fieldID }
    var documents: Bool { dataset.flag("documents") }
    var paused: Bool { dataset.flag("quarantined") }
    var sourceBound: Bool { dataset.flag("sourceBound") }
    var canOpen: Bool { !paused && !sourceBound }

    /// Distinguish a saved manager from a component joined to this Area.
    /// Older hosts only project bindings, so absence cannot prove removal.
    @MainActor func managerNotice(in client: ComponentClient) -> String? {
        guard !dataset.text("manager").isEmpty else {
            return documents ? nil : L10n.text("No managing component")
        }
        guard let manager, !manager.flag("invalid") else {
            return ccText("Managing component unavailable. Check installed components.",
                          "管理组件不可用，请检查已安装的组件。")
        }
        let different = manager.componentName != dataset.fieldName
        if client.supportsMembership && !client.isMember(manager) {
            return different
                ? ccText("\(manager.componentName) hasn’t been added to this Area.", "此领域尚未加入\(manager.componentName)。")
                : ccText("The managing component hasn’t been added to this Area.", "此领域尚未加入管理组件。")
        }
        guard different else { return nil }
        return ccText("Managed by \(manager.componentName)", "由\(manager.componentName)管理")
    }

    @MainActor static func list(_ client: ComponentClient) -> [Self] {
        guard client.area != nil, client.project == nil else { return [] }
        let names = Dictionary(grouping: client.datasets, by: \.fieldName)
        let copies = Dictionary(grouping: client.catalog?.items("copies") ?? []) { $0.text("binding") }
        let installations = client.installations
        return client.datasets.sorted {
            let comparison = $0.fieldName.localizedStandardCompare($1.fieldName)
            return comparison == .orderedSame ? $0.fieldID < $1.fieldID : comparison == .orderedAscending
        }.map { set in
            let managerID = set.text("manager")
            let manager = managerID.isEmpty ? nil : installations.first { $0.fieldID == managerID }
            let title = Self.distinct(set.fieldName, id: set.fieldID, matches: names[set.fieldName] ?? [])
            return Self(dataset: set, title: title, manager: manager,
                        copies: set.flag("documents") && !set.flag("quarantined") && !set.flag("sourceBound") ? copies[set.fieldID] ?? [] : [])
        }
    }

    static func distinct(_ title: String, id: String, matches: [ComponentJSON]) -> String {
        guard matches.count > 1 else { return title }
        let prefix = String(id.prefix(8))
        let suffix = matches.count(where: { $0.fieldID.hasPrefix(prefix) }) > 1 ? id : prefix
        return title + " (" + suffix + ")"
    }

    /// Narrow the list to matching declarations and adjacent migrations.
    /// The server still has to approve and reproduce the exact preview.
    func managers(in installations: [ComponentJSON]) -> [ComponentJSON] {
        guard canOpen else { return [] }
        return installations.filter { item in
            guard !item.flag("invalid"), item.fieldID != dataset.text("manager") else { return false }
            // Older catalogs may not advertise connector definitions.
            guard let connectors = item["connectors"]?.objectValue else { return true }
            if documents {
                return connectors.values.contains {
                    $0.flag("supportsDocuments") || $0.items("resources").contains { $0.text("type") == "documents" }
                }
            }
            guard let source = dataset["definition"] else { return true }
            let definitions = connectors.values.flatMap { $0.items("datasets") }
            if definitions.contains(source) { return true }
            guard let version = source["version"]?.intValue, version < Int.max else { return false }
            return definitions.contains {
                $0["id"] == source["id"] && $0["version"]?.intValue == version + 1 &&
                    $0["migration"]?["from"]?.intValue == version && $0["migration"]?.items("changes").isEmpty == false
            }
        }.sorted { $0.componentName.localizedStandardCompare($1.componentName) == .orderedAscending }
    }
}
