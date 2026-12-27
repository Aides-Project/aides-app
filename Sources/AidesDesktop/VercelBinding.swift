import AidesCore
import SwiftUI

/// A live connection is available only to the interactive page. Keep old
/// widget and skill bindings removable even when they cannot be enabled.
struct VercelBinding {
    let installation: String
    let scopes: Set<String>

    static func previewOnly(_ item: ComponentJSON, kind: String) -> Bool {
        item["manifest"]?.fieldID == VercelAccess.entry && (kind == "skill" || kind == "widget")
    }

    func accepts(_ account: ComponentJSON) -> Bool {
        let selected = account.strings("scopes")
        return account.text("installation") == installation && account.text("entry") == VercelAccess.entry &&
            account.text("declaration") == VercelAccess.entry && account.text("origin") == VercelAccess.origin &&
            account.text("method") == "oauth" && selected.count == account.items("scopes").count &&
            VercelAccess.valid(selected) && Set(selected).isSubset(of:scopes)
    }

    func permitted(_ binding: ComponentJSON, account: ComponentJSON?) -> Set<String> {
        guard let account, accepts(account), account.fieldID == binding.text("connection"),
              binding.text("installation") == installation, binding.text("entry") == VercelAccess.entry,
              binding.text("kind") == "connector", let choice = VercelTarget.selection(binding) else { return [] }
        var allowed: Set<String> = ["project"]
        let grants = account.strings("scopes")
        if choice.domain != nil {
            guard grants.contains("domains.read") else { return [] }
            allowed.insert("domains")
        }
        if grants.contains("deployments.read") { allowed.insert("deployments") }
        if grants.contains("events.read") { allowed.insert("events") }
        return allowed
    }

    func valid(_ binding: ComponentJSON, account: ComponentJSON?) -> Bool {
        let operations = Set(binding.strings("operations"))
        return !operations.isEmpty && operations.count == binding.items("operations").count &&
            operations.isSubset(of:permitted(binding,account:account)) &&
            (VercelTarget.selection(binding)?.domain == nil || operations.contains("domains"))
    }

    struct Request: Equatable {
        let epoch: UUID
        let channel: ComponentAccountChannel?
    }

    @MainActor
    static func load(_ request: Request, client: ComponentClient, item: ComponentJSON,
                     revision: Int) async throws -> Self {
        guard let channel = request.channel, let workspace = client.catalog?["workspaceID"] else {
            throw ComponentAccountAccess.Failure.offline
        }
        let access = try await ComponentAccountAccess.discover(client:client,installation:item.fieldID,
            entry:VercelAccess.entry,workspace:workspace,local:channel == .local,standard:false)
        try Task.checkCancellation()
        guard client.epoch == request.epoch, client.revision == revision, client.installations.contains(item)
        else { throw ComponentAccountAccess.Failure.expired }
        let profile = VercelAccess.profile(access,item:item)
        let scopes = VercelAccess.offered(profile,connector:item["connectors"]?[VercelAccess.entry])
        guard !scopes.isEmpty else { throw Unavailable(message:VercelAccess.unavailable(access.availability)) }
        return Self(installation:item.fieldID,scopes:Set(scopes))
    }

    struct Unavailable: Error { let message: String }
}

/// Keep partial input local. A slash typed into any one field must never turn
/// into an implicit grant for a second field.
struct VercelTarget {
    var team = ""
    var project = ""
    var domain = ""

    static func selection(_ binding: ComponentJSON) -> VercelSelection? {
        guard binding.items("resources").count == 1, let resource = binding.strings("resources").first else { return nil }
        return VercelSelection(resource)
    }

    init(_ binding: ComponentJSON) {
        if let prior = Self.selection(binding) {
            team = prior.team
            project = prior.project
            domain = prior.domain ?? ""
        }
    }

    // Validate only a nonempty edited field. Use the same parser as the
    // final selection without treating unfinished sibling fields as errors.
    func invalid(_ key: WritableKeyPath<VercelTarget, String>) -> Bool {
        guard !self[keyPath: key].isEmpty else { return false }
        var isolated = self
        if key != \.team { isolated.team = "team_1" }
        if key != \.project { isolated.project = "prj_1" }
        if key != \.domain { isolated.domain = "" }
        return isolated.resource == nil
    }

    var resource: String? {
        let value = team + "/" + project + (domain.isEmpty ? "" : "/" + domain)
        guard let selected = VercelSelection(value), selected.team == team, selected.project == project,
              (selected.domain ?? "") == domain else { return nil }
        return value
    }
}

extension BindingDraft {
    mutating func selectVercelAccount(_ id: String) {
        guard value.text("connection") != id else { return }
        vercelTarget = nil
        value = value.updating("connection",id.isEmpty ? nil : .string(id))
            .updating("resources",.array([])).updating("configuration",.object([:]))
            .updating("operations",.array([])).updating("eligible",.bool(false))
    }

    mutating func updateVercelTarget(_ key: WritableKeyPath<VercelTarget,String>, to input: String) {
        var target = vercelTarget ?? VercelTarget(value)
        guard target[keyPath:key] != input else { return }
        target[keyPath:key] = input
        if key == \.team { target.project = "" }
        if key != \.domain { target.domain = "" }
        vercelTarget = target
        value = value.updating("resources",.array([target.resource].compactMap { $0 }.map(ComponentJSON.string)))
            .updating("operations",.array([])).updating("eligible",.bool(false))
    }
}

struct VercelResourcePicker: View {
    @Binding var draft: BindingDraft
    let account: ComponentJSON
    private var target: VercelTarget { draft.vercelTarget ?? VercelTarget(draft.value) }

    private func field(_ key: WritableKeyPath<VercelTarget, String>, _ label: String, _ prompt: String) -> some View {
        let input = Binding<String>(get: { target[keyPath: key] }, set: { draft.updateVercelTarget(key, to: $0) })
        return VStack(alignment: .leading, spacing: 4) {
            DesktopEditableField(label, text: input, placeholder: prompt, onRevert: { [old = draft] in
                draft.revertResourceEdit(to: old)
            })
            if target.invalid(key) {
                let example = key == \.domain ? "app.example.com" : key == \.team ? "team_123" : "prj_123"
                Text(ccText("Check the format, for example \(example).", "请检查格式，例如 \(example)。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
            }
        }
    }

    var body: some View {
        field(\.team, L10n.text("Vercel team ID"), "team_…")
        field(\.project, L10n.text("Vercel project ID"), "prj_…")
        if account.strings("scopes").contains("domains.read") {
            VStack(alignment: .leading, spacing: 6) {
                field(\.domain, L10n.text("Exact domain (optional)"), "app.example.com")
                Text(L10n.text("To check a domain, enter its lowercase name without a URL or wildcard, then allow the domain check below."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
        }
        Text(L10n.text("Changing the account or target clears your operation choices. The host checks access on every read."))
            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
        if let resource = target.resource {
            DisclosureGroup(ccText("Full resource ID","完整资源 ID")) {
                Text(verbatim:resource).desktopUIFont(.callout).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}

extension ComponentClient {
    /// A page can declare more actions than its connector was granted.
    /// The host rechecks the registration and selected resource on each read.
    func vercelOperations(_ page: ComponentJSON) -> Set<String>? {
        guard let item = installations.first(where:{ $0.fieldID == page.text("installation") }),
              item["manifest"]?.fieldID == VercelAccess.entry else { return nil }
        guard item.isOfficial, page.text("kind") == "view", page.flag("enabled"),
              bindings.contains(page), !pagePresentation(page).needsReview,
              let id = page["connector"]?.stringValue,
              let connector = bindings.first(where:{ $0.fieldID == id }), !connector.flag("eligible"),
              let account = availableAccounts.first(where:{ $0.fieldID == connector.text("connection") })
        else { return [] }
        let reads = VercelAccess.reads(item["connectors"]?[VercelAccess.entry])
        let grant = VercelBinding(installation:item.fieldID,scopes:Set(account.strings("scopes")))
        return grant.permitted(connector,account:account).intersection(connector.strings("operations")).intersection(reads)
    }
}
