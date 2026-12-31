import AidesCore
import Foundation

/// New-account availability only. This is neither a grant nor a test of an
/// existing connection. Keep no identity choices, OAuth endpoints or secrets.
struct ComponentCapabilityServices: Equatable {
    enum Access: Equatable {
        case connect, tokenOnly, approval, unavailable, unknown
        var allowsNewAccount: Bool { self == .connect || self == .tokenOnly }
        var limit: String? {
            switch self {
            case .connect: nil
            case .tokenOnly: L10n.text("Only token access is available.")
            case .approval: L10n.text("Waiting for service approval")
            case .unavailable: L10n.text("New connections are unavailable on this host.")
            case .unknown: L10n.text("Could not verify service access.")
            }
        }
    }

    private let byEntry: [String: Access]
    init(_ entries: [String: Access] = [:]) { byEntry = entries }
    func canConnect(entry: String) -> Bool { byEntry[entry]?.allowsNewAccount == true }
    func limit(entry: String) -> String? { byEntry[entry]?.limit }
    func access(entry: String) -> Access { byEntry[entry] ?? .unknown }

    var serviceLimit: String? {
        // State the shared cause only once, without implying that unrelated
        // features or a previously authorized account have stopped working.
        let limits = [Access.approval, .unavailable, .tokenOnly, .unknown].filter { byEntry.values.contains($0) }
        guard !limits.isEmpty else { return nil }
        if limits.count == 1, let access = limits.first, byEntry.values.allSatisfy({ $0 == access }) {
            if access == .approval {
                return L10n.text("New connections are awaiting service approval.")
            }
            return access.limit
        }
        let sentences = limits.compactMap { access -> String? in
            switch access {
            case .approval: L10n.text("Some new connections are awaiting service approval.")
            case .unavailable: L10n.text("Some services cannot accept new connections.")
            case .tokenOnly: L10n.text("Some services require a token.")
            case .unknown: L10n.text("Some services could not be verified.")
            case .connect: nil
            }
        }
        return sentences.dropFirst().reduce(sentences.first ?? "") { previous, next in
            L10n.text("\(previous) \(next)", id: "componentAccess.sentences")
        }
    }

    @MainActor
    static func load(item: ComponentJSON, client: ComponentClient, workspace: Workspace) async -> Self {
        let entries = item["manifest"]?.items("connectors").map(\.fieldID).filter {
            item["connectors"]?[$0]?.items("connections").isEmpty == false
        } ?? []
        guard !entries.isEmpty else { return Self() }
        let fallback = Self(Dictionary(grouping: entries, by: { $0 }).mapValues { _ in Access.unknown })
        guard let channel = workspace.componentAccountChannel, let id = client.catalog?["workspaceID"],
              let uuid = UUID(uuidString: id.stringValue ?? ""),
              workspace.currentWorkspaceID == uuid || (channel == .local && workspace.currentWorkspaceID == nil),
              let revision = client.revision, client.installations.contains(item), !item.flag("invalid") else { return fallback }
        let epoch = client.epoch
        let connection = workspace.connectionRevision
        var result = [String: Access]()
        for entry in entries {
            guard !Task.isCancelled, epoch == client.epoch, revision == client.revision,
                  connection == workspace.connectionRevision else { return fallback }
            let standard = ComponentAccountAccess.requiresStandardProfile(item["connectors"]?[entry])
            let options = try? await ComponentAccountAccess.discover(client: client, installation: item.fieldID,
                entry: entry, workspace: id, local: channel == .local, standard: standard)
            result[entry] = resolve(options, item: item, entry: entry)
        }
        guard !Task.isCancelled, epoch == client.epoch, revision == client.revision,
              connection == workspace.connectionRevision, channel == workspace.componentAccountChannel,
              client.installations.contains(item) else { return fallback }
        return Self(result)
    }

    /// Use the same credential and profile contracts as the account editor.
    /// In particular, a blocked browser flow need not block a token route.
    static func resolve(_ access: ComponentAccountAccess?, item: ComponentJSON, entry: String) -> Access {
        guard let access, let connector = item["connectors"]?[entry] else { return .unknown }
        let choices = ComponentAccountDraft.declarations(connector)
        let standard = ComponentAccountAccess.requiresStandardProfile(connector)
        if GitHubSignIn.matches(item, entry: entry) {
            return GitHubSignIn(item: item, access: access) == nil ? .tokenOnly : .connect
        }
        if entry == CloudflareConnection.entry, CloudflareConnection.matches(choices), !standard,
           !access.reserves(CloudflareConnection.origin, entry: entry, declaration: entry) {
            guard item.isOfficial, access.pairedCallbacks, access.availability == "available",
                  let profile = access.profile(entry: entry, choice: choices.first, standard: false),
                  CloudflareConnection.validProfile(profile) else { return .tokenOnly }
            return .connect
        }
        switch access.availability {
        case "missingReview": return .approval
        case "unregistered", "untrustedComponent", "withdrawn", "disabled", "expired", "incompatible": return .unavailable
        case "available", nil: break
        default: return .unknown
        }
        if let source = ComponentServiceSource.source(entry), source.method != "oauth" {
            guard !standard, access.pairedCallbacks, !access.manualScopes.isEmpty,
                  choices.count == 1, choices.first?.fieldID == entry, choices.first?.text("origin") == source.origin,
                  item["manifest"]?.fieldID == source.component,
                  !access.reserves(source.origin, entry: entry, declaration: entry) else { return .unknown }
            return .connect
        }
        if entry == VercelAccess.entry {
            let profile = VercelAccess.profile(access, item: item)
            return VercelAccess.offered(profile, connector: connector).isEmpty ? .unknown : .connect
        }
        guard choices.count == 1, let choice = choices.first else { return .unknown }
        let browser = standard || ComponentAccountDraft().browserRequired(entry: entry, choices: choices) ||
            access.reserves(choice.text("origin"), entry: entry, declaration: choice.fieldID)
        if !browser {
            if ComponentMailProfile.connector(entry: entry, choices: choices) != nil ||
                ComponentStorageProfile.connector(entry: entry, choices: choices) == .webdav ||
                NotionConnection.matches(entry: entry, choices: choices) { return .connect }
            return .unknown
        }
        guard let profile = access.profile(entry: entry, choice: choice, standard: standard),
              !standard || item.isOfficial else { return .unknown }
        if ComponentServiceSource.source(entry) != nil || HostCapability.isEcosystemProfile(entry) ||
            ReviewedAccountConsent.family(entry) != nil || connector.items("operations").contains(where: {
                $0["execution"]?["profile"]?.fieldID.hasPrefix("oauth.v2.") == true
            }) {
            guard item.isOfficial, ReviewedAccountConsent(profile) != nil else { return .unknown }
            if let family = ReviewedAccountConsent.family(entry), profile.text("ecosystem") != family { return .unknown }
        }
        if let drive = GoogleDrivePurpose(rawValue: entry) {
            guard item.isOfficial, !drive.offered(profile, connector: connector).isEmpty else { return .unknown }
        }
        if let mail = MailConsent(rawValue: entry) {
            guard mail.matches(choices), mail.accepts(profile), !mail.offered(profile, connector: connector).isEmpty,
                  !mail.google || (item.isOfficial && access.pairedCallbacks && access.availability == "available")
            else { return .unknown }
        }
        if ComponentOAuthService(rawValue: entry) == .onedrive {
            guard ComponentStorageProfile.connector(entry: entry, choices: choices) == .onedrive,
                  OneDriveConsent(profile)?.offered(by: connector).isEmpty == false else { return .unknown }
        }
        return .connect
    }
}
