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

    static func repository(_ name: String, version: String) -> Self? {
        let prefix = "aides-project/comp-"
        let lower = name.lowercased()
        guard lower.hasPrefix(prefix) else { return nil }
        let id = String(lower.dropFirst(prefix.count))
        guard validID(id) else { return nil }
        return Self(id: id, version: version)
    }

    static func installed(_ item: ComponentJSON) -> Self? {
        guard item.isOfficial, let id = item["manifest"]?["id"]?.stringValue, validID(id),
              item["ownerID"]?.intValue == 368857922, let repositoryID = item["repositoryID"]?.intValue,
              repositoryID > 0, let generation = item["generation"]?.stringValue else { return nil }
        return Self(id: id, installation: item.fieldID, generation: generation, repositoryID: repositoryID)
    }
}

extension ComponentJSON {
    var isOfficial: Bool { text("source") == "github" && flag("official") }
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
        let matches = index.items("entries").filter { $0.fieldID == target.id }
        let installed = installations.filter { $0.isOfficial && $0["manifest"]?.fieldID == target.id }
        entry = matches.first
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
        } else if (!target.version.isEmpty && target.version != item.text("version")) ||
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
        for key in ["catalogRevision","workspaceID","deviceID"] { fields[key] = index[key] }
        fields["installation"] = selection["installation"]
        fields["generation"] = selection["generation"]
        request = fields
    }
}


/// The review uses the validated catalog verbatim for targets, including any
/// program or network origin, regardless of which component declares it.
struct ComponentImpact {
    let sensitive: [String]

    init(_ capabilities: [ComponentJSON]) {
        let effects = capabilities.flatMap { $0.strings("effects") }.filter { $0 != "read" }
        let targets = capabilities.flatMap { operation in
            ["program", "destination", "connection"].compactMap { operation[$0]?.stringValue }
        }
        var seen = Set<String>()
        sensitive = (Self.labels(effects) + targets).filter { seen.insert($0).inserted }
    }

    static func labels(_ effects: [String]) -> [String] {
        let names = ["read":"Read", "create":"Create", "update":"Update", "delete":"Delete",
                     "execute":"Execute", "outbound":"Send data"]
        return effects.map { L10n.lookup(names[$0] ?? $0) }
    }
}
