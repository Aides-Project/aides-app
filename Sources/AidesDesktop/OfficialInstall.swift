import AidesCore
import Foundation

enum AidesSite {
    static let repository = URL(string: "https://github.com/Aides-Project/aides-app")!

    static func page(_ path: String = "", language: AppLanguage = DesktopLocalization.shared.language) -> URL {
        let base = language.resolved == .simplifiedChinese ? "https://aides.dev/zh/" : "https://aides.dev/"
        return URL(string: base + path)!
    }

    static func source(_ repository: String) -> URL? {
        guard repository.wholeMatch(of: /[a-zA-Z0-9-]+\/[a-zA-Z0-9_-][a-zA-Z0-9._-]*/) != nil else { return nil }
        return URL(string: "https://github.com/" + repository)
    }

    static func marketplace(_ id: String) -> URL? {
        guard OfficialInstallRequest.validID(id) else { return nil }
        return page("marketplace/" + id)
    }
}

/// A custom URL can select a short ID only. The remaining fields are supplied
/// by native settings when the user reviews a specific installed instance.
struct OfficialInstallRequest: Identifiable, Equatable {
    let id: String
    var version: String = ""
    var installation: String?
    var generation: String?
    var repositoryID: Int?
    var pin: Pin?

    /// An in-app choice must still describe the exact server projection the
    /// user selected. A deep link has no authority to supply any of this.
    struct Pin: Equatable {
        let entry: ComponentJSON
        let selection: ComponentJSON
        let catalogRevision: Int
        let revision: Int
        let workspace: UUID
        let device: UUID
        let previousVersion: String?
        let previousDigest: String?
    }

    static func pinned(entry: ComponentJSON, index: ComponentJSON, installation: ComponentJSON?) -> Self? {
        guard !entry.isRetiredRepository, validID(entry.fieldID), !entry.text("version").isEmpty,
              entry["ownerID"]?.intValue == 368857922, (entry["repositoryID"]?.intValue ?? 0) > 0,
              entry.text("repository") == "Aides-Project/comp-" + entry.fieldID,
              entry.text("digest").wholeMatch(of: /[a-f0-9]{64}/) != nil,
              index["registryVersion"]?.intValue == 2, index["cached"] == .bool(false),
              index.items("entries").filter({ $0.fieldID == entry.fieldID }) == [entry],
              let selection = index["selections"]?[entry.fieldID],
              let catalogRevision = index["catalogRevision"]?.intValue,
              let revision = index["revision"]?.intValue,
              let workspace = UUID(uuidString: index.text("workspaceID")),
              let device = UUID(uuidString: index.text("deviceID")),
              selection["installation"] == installation?["id"],
              selection["generation"] == installation?["generation"] else { return nil }
        var target = Self(id: entry.fieldID)
        if let installation {
            guard let existing = installed(installation), existing.id == target.id,
                  installation["repositoryID"] == entry["repositoryID"] else { return nil }
            target = existing
        }
        target.version = entry.text("version")
        target.pin = Pin(entry: entry, selection: selection, catalogRevision: catalogRevision, revision: revision,
                         workspace: workspace, device: device, previousVersion: installation?["manifest"]?["version"]?.stringValue,
                         previousDigest: installation?["digest"]?.stringValue)
        return target
    }

    static func validID(_ text: String) -> Bool {
        text.wholeMatch(of: /[a-z][a-z0-9_-]{0,63}/) != nil
    }

    static func link(_ url: URL) -> Self? {
        let prefix = "aides://install/"
        let original = url.absoluteString
        guard original.hasPrefix(prefix), original.utf8.count <= prefix.utf8.count + 64 else { return nil }
        let id = String(original.dropFirst(prefix.count))
        guard validID(id) else { return nil }
        return Self(id: id)
    }

    static func installed(_ item: ComponentJSON) -> Self? {
        guard item.isOfficial, UUID(uuidString: item.fieldID) != nil, let id = item["manifest"]?["id"]?.stringValue, validID(id),
              item["ownerID"]?.intValue == 368857922, let repositoryID = item["repositoryID"]?.intValue,
              repositoryID > 0, let generation = item["generation"]?.stringValue,
              UUID(uuidString: generation) != nil else { return nil }
        return Self(id: id, installation: item.fieldID, generation: generation, repositoryID: repositoryID)
    }
}

extension ComponentJSON {
    var isOfficial: Bool { text("source") == "github" && flag("official") }
    var isRetiredInstallation: Bool { isOfficial && isRetiredRepository }
    var acceptsOfficialUpdates: Bool { isOfficial && !isRetiredRepository }

    var retirementUninstallNotice: String {
        ccText("You can’t reinstall this component after uninstalling it. The built-in terminal in chat requires separate permission.",
               "卸载后，无法重新安装此组件。普通聊天中的内置终端需单独授权。")
    }

    var retirementNotice: String {
        var text = ccText("This component is closed to new installations and new grants.",
                          "此组件不再接受新安装或新增授权。")
        if (self["bindingCount"]?.intValue ?? 0) > 0 {
            text += ccText(" Existing bindings are preserved.", "原有绑定保留。")
        }
        return text + ccText(" The built-in terminal in ordinary chat requires separate permission.",
                             "普通聊天中的内置终端需单独授权。")
    }
}

/// A URL received during launch waits for the configured connection exactly
/// once. A later reconnect must never revive an intent from a failed pairing.
struct OfficialInstallQueue {
    private var pending: OfficialInstallRequest?
    var review: OfficialInstallRequest?

    mutating func open(_ target: OfficialInstallRequest, restored: Bool, connected: Bool) {
        guard review == nil, pending == nil else { return }
        if !restored { pending = target }
        else if connected { review = target }
    }

    mutating func restored(connected: Bool) {
        if connected, review == nil { review = pending }
        pending = nil
    }

    mutating func invalidate() {
        pending = nil
        review = nil
    }
}

/// Strict capability negotiation. An older or offline server may supply a
/// readable catalog, but cannot supply a valid confirmation for a new install.
struct OfficialReview {
    let index: ComponentJSON
    let entry: ComponentJSON?
    let status: String
    let request: [String:ComponentJSON]?
    let revision: Int

    init(index: ComponentJSON, target: OfficialInstallRequest, device: UUID,
         installations: [ComponentJSON], revision: Int) throws {
        guard index["schemaVersion"]?.intValue == 1,
              index["deviceID"]?.stringValue == device.uuidString,
              UUID(uuidString: index.text("workspaceID")) != nil,
              index["revision"]?.intValue == revision, let number = index["catalogRevision"]?.intValue, number > 0,
              index["cached"]?.boolValue != nil, index["entries"]?.arrayValue != nil,
              index["selections"]?.objectValue != nil else { throw ServerError.invalidResponse }
        self.index = index
        self.revision = revision
        guard OfficialInstallRequest.validID(target.id) else { throw ServerError.invalidResponse }
        let matches = index.items("entries").filter { $0.fieldID == target.id && !$0.isRetiredRepository }
        let installed = installations.filter { $0.isOfficial && $0["manifest"]?.fieldID == target.id }
        entry = matches.first
        if target.pin != nil {
            guard let entry, target == OfficialInstallRequest.pinned(entry: entry, index: index, installation: installed.first)
            else { throw OfficialInstallError.changed }
        }
        guard let item = matches.first else {
            status = index.flag("cached") ? "offline" : installed.isEmpty ? "unlisted" : "withdrawn"
            request = nil
            return
        }
        guard matches.count == 1, item["ownerID"]?.intValue == 368857922,
              let repositoryID = item["repositoryID"]?.intValue, repositoryID > 0,
              let selection = index["selections"]?[target.id],
              item.text("repository") == "Aides-Project/comp-" + target.id else { throw ServerError.invalidResponse }
        let state = selection.text("status")
        if index.flag("cached") {
            status = "offline"
        } else if index["registryVersion"]?.intValue != 2 {
            // The manage API is still v1. A server without signed v2 can be
            // browsed by a paired device, but must not handle a new confirmation.
            status = "incompatible"
        } else if item.text("digest").wholeMatch(of: /[a-f0-9]{64}/) == nil ||
                    item.text("version").isEmpty || (!target.version.isEmpty && target.version != item.text("version")) ||
                    (target.installation != nil && (target.installation != selection["installation"]?.stringValue ||
                        target.generation != selection["generation"]?.stringValue || target.repositoryID != repositoryID)) {
            status = "blocked"
        } else if state == "installable" {
            status = installed.isEmpty && selection["installation"] == nil && selection["generation"] == nil ? state : "blocked"
        } else if ["available","repair","installed"].contains(state) {
            let same = installed.count == 1 && installed.first?["id"] == selection["installation"] &&
                installed.first?["generation"] == selection["generation"] &&
                installed.first?["repositoryID"]?.intValue == repositoryID &&
                installed.first?["ownerID"]?.intValue == 368857922 &&
                UUID(uuidString: selection.text("installation")) != nil && UUID(uuidString: selection.text("generation")) != nil
            status = same ? state : "blocked"
        } else { status = state == "incompatible" ? state : "blocked" }
        guard ["installable","available","repair"].contains(status) else { request = nil; return }
        var fields: [String:ComponentJSON] = ["delivery": .string("registry"), "catalogEntry": item]
        for key in ["catalogRevision","registryVersion","workspaceID","deviceID"] { fields[key] = index[key] }
        fields["installation"] = selection["installation"]
        fields["generation"] = selection["generation"]
        request = fields
    }

    /// Even an authenticated receipt only names a generation. Validate the
    /// refreshed package and its origin before offering any setup operation.
    func verifiedInstallation(_ receipt: ComponentJSON, catalog: ComponentJSON?) -> ComponentJSON? {
        guard request != nil || status == "installed",
              let entry, let catalog, index["workspaceID"] == catalog["workspaceID"],
              catalog.flag("memberships"), let revision = catalog["revision"]?.intValue,
              revision >= self.revision,
              UUID(uuidString: receipt.text("installation")) != nil,
              UUID(uuidString: receipt.text("generation")) != nil else { return nil }
        if let existing = request?["installation"], existing != receipt["installation"] { return nil }
        if status == "available", request?["generation"] == receipt["generation"] { return nil }
        let matches = catalog.items("installations").filter {
            $0["id"] == receipt["installation"] || ($0.isOfficial && $0["manifest"]?.fieldID == entry.fieldID)
        }
        guard matches.count == 1, let row = matches.first, row.isOfficial, row.canJoinArea,
              row["id"] == receipt["installation"], row["generation"] == receipt["generation"],
              row["repositoryID"] == entry["repositoryID"], row["ownerID"] == entry["ownerID"],
              row["manifest"]?["id"] == entry["id"], row["manifest"]?["version"] == entry["version"],
              row["digest"] == entry["digest"] else { return nil }
        return row
    }
}

enum OfficialInstallError: Error {
    case changed, unverified
}

/// One user confirmation consumes one ticket, including when a reply is lost.
/// Neither preflight failure nor a read-back failure can replay the write.
@MainActor
final class OfficialInstallTicket {
    let review: OfficialReview
    private var consumed = false
    private(set) var verifiedReceipt: ComponentJSON?

    init(_ review: OfficialReview) { self.review = review }

    func submit(using client: ComponentClient, current: () -> Bool) async throws -> ComponentJSON {
        guard !consumed, current(), client.supportsMembership, let request = review.request, let entry = review.entry,
              let device = UUID(uuidString: review.index.text("deviceID")),
              client.catalog?["workspaceID"] == review.index["workspaceID"],
              client.revision == review.revision, !client.busy else { throw OfficialInstallError.changed }
        consumed = true
        let fresh = try await client.request("index")
        guard current(), client.supportsMembership, client.revision == review.revision,
              client.catalog?["workspaceID"] == review.index["workspaceID"],
              let check = try? OfficialReview(index: fresh, target: OfficialInstallRequest(id: entry.fieldID),
                                              device: device, installations: client.installations, revision: review.revision),
              check.status == review.status, check.request == request else { throw OfficialInstallError.changed }
        let receipt: ComponentJSON
        do {
            receipt = try await client.change("install", request, at: review.revision)
        } catch {
            // change() already reconciled once on the original lease. A
            // refreshed catalog cannot stand in for a missing receipt.
            if case ServerError.response(status: 409, message: _) = error { throw OfficialInstallError.changed }
            throw error
        }
        guard current() else { throw CancellationError() }
        guard let row = review.verifiedInstallation(receipt, catalog: client.catalog)
        else { throw OfficialInstallError.unverified }
        verifiedReceipt = receipt
        return row
    }
}


/// The review uses the validated catalog verbatim for targets, including any
/// program or network origin, regardless of which component declares it.
struct ComponentImpact {
    let effects: [String]
    let destinations: [String]
    let programs: [String]
    let resourceTypes: [String]
    let missingDestination: Bool
    let missingProgram: Bool
    let sensitive: [String]

    init(_ capabilities: [ComponentJSON]) {
        let declared = capabilities.flatMap { $0.strings("effects") }
        effects = Self.unique(declared)
        destinations = Self.unique(capabilities.map { $0.text("destination") })
        programs = Self.unique(capabilities.map { $0.text("program") })
        resourceTypes = Self.unique(capabilities.flatMap { $0.strings("resources") })
        // Keep the gap visible even when other operations have explicit targets.
        // A connection ID is not an origin and a host adapter is not a program.
        missingDestination = capabilities.contains {
            $0.strings("effects").contains("outbound") && $0.text("destination").isEmpty
        }
        missingProgram = capabilities.contains {
            $0.strings("effects").contains("execute") && $0.text("program").isEmpty
        }
        let targets = capabilities.flatMap { operation in
            ["program", "destination", "connection"].compactMap { operation[$0]?.stringValue }
        }
        sensitive = Self.unique(Self.labels(effects.filter { $0 != "read" }) + targets)
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Each effect appears once in the summary. Keep unknown declarations
    /// visible, and leave per-operation identifiers in the expanded review.
    var dataActions: [String] {
        Self.labels(effects.filter { $0 != "execute" && $0 != "outbound" })
    }

    var resourceNames: [String] {
        // Host connectors also use directory scopes for service-specific
        // sources, so don't imply they grant access to a Mac's filesystem.
        Self.unique(resourceTypes.map {
            switch $0 {
            case "file": ccText("Files", "文件")
            case "folder": ccText("Folders", "文件夹")
            case "directory": ccText("Selected sources", "所选来源")
            case "documents": ccText("Documents", "文档")
            case "dataset": ccText("Data collections", "数据集合")
            default: ccText("Other resources", "其他资源")
            }
        })
    }

    var outboundTargets: [String] {
        destinations + (missingDestination
            ? [ccText("Some destinations aren't listed. Check before sending.", "部分外发目标未列出，请在发送前核对。")] : [])
    }

    var executionTargets: [String] {
        programs + (missingProgram
            ? [ccText("Some operations can run without a named program.", "部分操作可执行，但未列出程序名。")] : [])
    }

    static func labels(_ effects: [String]) -> [String] {
        let names = ["read":"Read", "create":"Create", "update":"Update", "delete":"Delete",
                     "execute":"Execute", "outbound":"Send data"]
        return effects.map { L10n.lookup(names[$0] ?? $0) }
    }
}

/// Compare only the declarations the signed index actually supplies. Do not
/// expose the old connector's URL path, credentials or configuration.
struct OfficialCapabilityChanges {
    let changed: [String]
    let removed: [String]
    let expandedAccess: [String]

    init?(installed: ComponentJSON, proposed: [ComponentJSON]) {
        guard !installed.flag("invalid"), let connectors = installed["connectors"]?.objectValue else { return nil }
        var old = [String: ComponentJSON]()
        for (id, connector) in connectors {
            let resources = Set(connector.items("resources").compactMap { $0["type"]?.stringValue })
            for op in connector.items("operations") {
                guard let execution = op["execution"] else { return nil }
                var fields: [String:ComponentJSON] = ["connector": .string(id),
                    "resources": .array(resources.sorted().map(ComponentJSON.string))]
                fields["operation"] = op["id"]
                fields["adapter"] = execution["adapter"]
                fields["program"] = execution["program"]
                for key in ["connection", "availability", "effects"] { fields[key] = op[key] }
                if let url = execution["url"]?.stringValue, let host = URL(string: url)?.host {
                    fields["destination"] = .string("https://" + host)
                } else if let connection = op["connection"] {
                    fields["destination"] = connector.items("connections").first { $0["id"] == connection }?["origin"]
                }
                old[id + "." + op.fieldID] = .object(fields)
            }
        }
        var differences = [String]()
        var expanded = Set<String>()
        for operation in proposed {
            let key = operation.text("connector") + "." + operation.text("operation")
            let resources = operation.strings("resources").sorted().map(ComponentJSON.string)
            let previous = old.removeValue(forKey: key)
            if previous != operation.updating("resources", .array(resources)) {
                differences.append(key)
                // Compare each operation separately. Existing access in one
                // operation cannot cover a new declaration in another.
                expanded.formUnion(Set(operation.strings("effects")).subtracting(previous?.strings("effects") ?? []))
                for field in ["destination", "program", "connection"] where operation[field] != nil && operation[field] != previous?[field] {
                    expanded.insert(field)
                }
                if !Set(operation.strings("resources")).isSubset(of: previous?.strings("resources") ?? []) {
                    expanded.insert("resources")
                }
            }
        }
        changed = differences
        removed = old.keys.sorted()
        expandedAccess = expanded.sorted()
    }

    var expandedLabels: [String] {
        expandedAccess.map { key in
            switch key {
            case "destination": ccText("External destination", "外发目标")
            case "program": ccText("Program", "执行程序")
            case "connection": ccText("Account connection", "账户连接")
            case "resources": ccText("Resource scope", "资源范围")
            default: ComponentImpact.labels([key])[0]
            }
        }
    }
}
