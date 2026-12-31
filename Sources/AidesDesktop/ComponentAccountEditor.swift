import AidesCore
import SwiftUI
import AppKit

extension ComponentJSON {
    var allowsCredentialReplacement: Bool {
        ComponentServiceSource.source(text("entry"))?.requiresNextcloudLogin != true &&
            ["token","appPassword"].contains(text("method")) &&
            !ComponentOAuthService.required(entry:text("entry"),declaration:text("declaration"),origin:text("origin"))
    }

    var accountDetail: String {
        if text("entry") == "repository", text("origin") == GitHubSignIn.origin {
            return text("method") == "oauth" ? "GitHub App" : L10n.text("GitHub access token")
        }
        if let mail = MailConsent(rawValue:text("entry")), mail.matches(self) {
            return mail.summary(strings("scopes"))
        }
        if text("origin") == CloudflareConnection.origin, text("declaration") == CloudflareConnection.entry {
            let method = text("method") == "oauth" ? "OAuth" : "API Token"
            return (["Cloudflare " + method] + strings("scopes")).joined(separator: "\n")
        }
        if let summary = GroupSourceConsent.summary(strings("scopes"), entry:text("entry"),
            declaration:text("declaration"), method:text("method"), origin:text("origin")) {
            return text("entry") + "\n" + summary
        }
        if let source = ComponentServiceSource.source(text("entry")), source.bound,
           source.id == text("declaration"), source.origin == text("origin") {
            return ([source.id] + strings("scopes")).joined(separator: "\n")
        }
        let title = NotionConnection.matches(self) ? "Notion" : ComponentMailProfile.account(self)?.title ?? ComponentStorageProfile.account(self)?.title
        let purpose = GoogleDrivePurpose(rawValue:text("entry"))
        let service = (purpose?.title ?? title).map { [$0] } ?? [text("origin"), text("declaration")]
        let permissions = ComponentStorageProfile.scopeSummary(strings("scopes"), entry:text("entry"),
            declaration:text("declaration"), method:text("method"), origin:text("origin"))
        return (service + [permissions])
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

struct ReplaceComponentAccount: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let item: ComponentJSON
    let account: ComponentJSON
    @ViewState private var editing = false

    var body: some View {
        Button(L10n.text("Replace credential…")) { editing = true }
            .sheet(isPresented:$editing) {
                ComponentAccountEditor(workspace:workspace,client:client,revision:revision,item:item,
                    entry:.object(["id":.string(account.text("entry"))]), replacing:account)
                    .componentSettingsStyle()
            }
    }
}

/// The form keeps the secret out of the reusable binding draft and catalog.
/// Picking a different service discards everything specific to the former one.
struct ComponentAccountDraft: Equatable {
    var name = ""
    var origin = ""
    var declaration = ""
    var method = "token"
    var subject = ""
    var healthDisplayConsent = false
    var scopeText = "" {
        didSet { if oldValue != scopeText { healthDisplayConsent = false } }
    }
    var endpoint = ""
    var privateNetwork = false
    var mailServer = ComponentMailProfile.Server()
    var limited = false
    var expiry = Date.now.addingTimeInterval(3600)

    var scopes: [String] { scopeText.split(whereSeparator:{ $0.isWhitespace || $0 == "," }).map(String.init) }

    static func declarations(_ connector: ComponentJSON?) -> [ComponentJSON] {
        let ids = Set(connector?.items("operations").filter {
            $0["execution"]?.text("adapter") == "host"
        }.compactMap { $0["connection"]?.stringValue } ?? [])
        return connector?.items("connections").filter { ids.contains($0.fieldID) } ?? []
    }

    // Resolve a single declared service before onAppear, including while the
    // host profile request is pending. Never briefly offer a password fallback.
    func browserRequired(entry: String, choices: [ComponentJSON], replacing: ComponentJSON? = nil) -> Bool {
        if let source = ComponentServiceSource.source(entry) { return source.method == "oauth" }
        if HostCapability.isEcosystemProfile(entry) || ReviewedAccountConsent.family(entry) != nil { return true }
        if let replacing {
            return ComponentOAuthService.required(entry:entry,declaration:replacing.text("declaration"),
                                                  origin:replacing.text("origin"))
        }
        let choice = choices.count == 1 ? choices.first : choices.first { $0.fieldID == declaration }
        return ComponentOAuthService.required(entry:entry,declaration:choice?.fieldID ?? declaration,
                                              origin:choice?.text("origin") ?? origin.trimmed)
    }

    func profileScopes(choices: [ComponentJSON], profiles: [ComponentJSON]) -> [String] {
        guard let choice = choices.first(where:{ $0.fieldID == declaration }) else { return [] }
        let matching = profiles.filter { $0["origin"] == choice["origin"] && $0["declaration"] == choice["id"] }
        return matching.count == 1 ? matching[0].strings("scopes") : []
    }

    func fields(installation:String,entry:String,choices:[ComponentJSON],replacing:ComponentJSON?,
                allowedOAuthScopes: [String] = [], standard: Bool = false,
                verifiesIdentity: Bool = false, manualScopes: [String] = [],
                reviewedProfile: ComponentJSON? = nil) -> [String:ComponentJSON]? {
        if reviewedProfile != nil || ComponentServiceSource.source(entry) != nil ||
            HostCapability.isEcosystemProfile(entry) || ReviewedAccountConsent.family(entry) != nil {
            return serviceFields(installation:installation,entry:entry,choices:choices,replacing:replacing,
                                 manualScopes:manualScopes,profile:reviewedProfile)
        }
        if entry == CloudflareConnection.entry {
            guard !standard, !verifiesIdentity,
                  CloudflareConnection.accepts(self,choices:choices,replacing:replacing,
                                               installation:installation,offered:allowedOAuthScopes) else { return nil }
        }
        let verifiedSubject = standard || verifiesIdentity
        if verifiedSubject {
            guard replacing == nil, !choices.isEmpty, method == "oauth", subject.isEmpty else { return nil }
        }
        if standard {
            guard choices.count == 1, declaration == entry, scopes == ["read"], allowedOAuthScopes == scopes else { return nil }
        }
        if replacing == nil {
            if let mail = ComponentMailProfile(rawValue:entry) {
                guard declaration == entry, ComponentMailProfile.connector(entry:entry, choices:choices) == mail else { return nil }
            }
            if entry == "webdav" {
                guard declaration == entry, ComponentStorageProfile.connector(entry:entry, choices:choices) == .webdav else { return nil }
            }
        }
        if entry == NotionConnection.declaration || declaration == NotionConnection.declaration ||
            replacing?.text("declaration") == NotionConnection.declaration {
            guard NotionConnection.matches(entry: entry, choices: choices),
                  method == "token", endpoint.isEmpty, !privateNetwork, NotionConnection.allows(scopes)
            else { return nil }
            if let replacing {
                guard NotionConnection.matches(replacing) else { return nil }
            } else {
                guard declaration == NotionConnection.declaration, NotionConnection.validID(subject.trimmed)
                else { return nil }
            }
        }
        if entry == VercelAccess.entry || declaration == VercelAccess.entry {
            guard entry == VercelAccess.entry, declaration == entry, choices.count == 1,
                  !standard, verifiesIdentity, VercelAccess.valid(allowedOAuthScopes), VercelAccess.valid(scopes)
            else { return nil }
        }
        if MailConsent(rawValue:entry) != nil || MailConsent(rawValue:declaration) != nil ||
            MailConsent(rawValue:replacing?.text("declaration") ?? "") != nil {
            guard let mail = MailConsent(rawValue:entry), replacing == nil, !standard, declaration == entry,
                  mail.matches(choices), method == "oauth", mail.valid(scopes) else { return nil }
        }
        var payload = [String:ComponentJSON]()
        if let drive = GoogleDrivePurpose(rawValue:entry) {
            guard replacing == nil, !standard, verifiesIdentity, declaration == entry, choices.count == 1,
                  choices.first?.text("origin") == drive.origin, drive.permits(Set(scopes)) else { return nil }
            payload["drivePurpose"] = .string(entry)
        }
        if let replacing {
            guard replacing.text("installation") == installation, replacing.text("entry") == entry,
                  replacing.allowsCredentialReplacement,
                  Set(scopes).isSubset(of:replacing.strings("scopes")) else { return nil }
            if let mail = ComponentMailProfile(rawValue: replacing.text("declaration")) {
                guard ComponentMailProfile.account(replacing) == mail, method == "appPassword",
                      mail.allows(scopes) else { return nil }
            }
            if GoogleDrivePurpose(rawValue:entry) == nil, let profile = ComponentStorageProfile(rawValue:replacing.text("declaration")) {
                guard profile == .webdav, ComponentStorageProfile.account(replacing) == profile,
                      method == profile.method, profile.allows(scopes) else { return nil }
            }
            payload["connection"] = .string(replacing.fieldID)
        } else {
            guard !name.trimmed.isEmpty else { return nil }
            payload["installation"] = .string(installation)
            payload["entry"] = .string(entry)
            payload["name"] = .string(name.trimmed)
            if choices.isEmpty {
                guard origin.trimmed.hasPrefix("https://"), !browserRequired(entry:entry,choices:choices) else { return nil }
                payload["origin"] = .string(origin.trimmed)
                return payload
            }
            guard let choice = choices.first(where:{ $0.fieldID == declaration }), verifiedSubject || !subject.trimmed.isEmpty,
                  ["appPassword","token","oauth"].contains(method), choice.text("origin").hasPrefix("https://") else { return nil }
            if ComponentOAuthService.required(entry:entry,declaration:declaration,origin:choice.text("origin"),
                                              endpoint:endpoint.trimmed) {
                guard method == "oauth", ComponentOAuthService.matches(entry:entry,declaration:declaration,
                                                                       origin:choice.text("origin")) else { return nil }
            }
            if GoogleDrivePurpose(rawValue:entry) == nil, let profile = ComponentStorageProfile(rawValue:declaration) {
                guard ComponentStorageProfile.connector(entry:entry,choices:choices) == profile else { return nil }
                if verifiedSubject {
                    guard profile == .onedrive, profile.allows(scopes) else { return nil }
                } else if !profile.accepts(self) { return nil }
            }
            if method == "oauth" {
                guard endpoint.isEmpty, !privateNetwork, !limited, Set(scopes).isSubset(of:allowedOAuthScopes) else { return nil }
            }
            // The host replaces the placeholder only after provider identity verification.
            payload["subject"] = .string(verifiedSubject ? "oauth" : subject.trimmed)
            payload["method"] = .string(method)
            payload["origin"] = choice["origin"]
            payload["declaration"] = choice["id"]
            if let mail = ComponentMailProfile(rawValue: declaration) {
                guard entry == declaration, choice.text("origin") == mail.origin, method == "appPassword",
                      endpoint.isEmpty, mail.acceptsLogin(subject.trimmed), mail.allows(scopes),
                      let address = mail.endpoint(mailServer, privateNetwork: privateNetwork),
                      !ComponentOAuthService.required(entry:entry,declaration:declaration,origin:address) else { return nil }
                payload["endpoint"] = .string(address)
                payload["privateNetwork"] = .bool(privateNetwork)
            } else if !endpoint.trimmed.isEmpty {
                payload["endpoint"] = .string(endpoint.trimmed)
                payload["privateNetwork"] = .bool(privateNetwork)
            }
        }
        guard !scopes.isEmpty, Set(scopes).count == scopes.count, !limited || expiry > .now else { return nil }
        payload["scopes"] = .array(scopes.map(ComponentJSON.string))
        if limited { payload["expiresAt"] = .number(expiry.timeIntervalSince1970.rounded(.up)) }
        return payload
    }
}

struct ComponentAccountEditor: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let item: ComponentJSON
    let entry: ComponentJSON
    var replacing: ComponentJSON?
    var reauthorizeConnection: UUID?
    var reauthorizationLabel: String?
    var connected: (UUID) -> Void = { _ in }
    var finish: (() -> Void)?
    @ViewState private var original: ComponentAccountDraft?
    @ViewState private var closed = false
    @ViewState private var selectedIdentity = ComponentSignInIdentity.Target.undecided
    @ViewState private var draft = ComponentAccountDraft()
    @ViewState private var secret = ""
    @ViewState private var access: ComponentAccountAccess?
    @ViewState private var reload = UUID()
    @ViewState private var verifying = false
    @ViewState private var saving = false
    @ViewState private var signInOwner = WorkspacePresentation()
    @ViewState private var signIn: Task<Void,Never>?
    @ViewState private var confirmDiscard = false
    @ViewState private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var choices: [ComponentJSON] {
        ComponentAccountDraft.declarations(item["connectors"]?[entry.fieldID])
    }
    private var mail: ComponentMailProfile? {
        if let replacing { return ComponentMailProfile.account(replacing) }
        return ComponentMailProfile.connector(entry:entry.fieldID,choices:choices)
    }
    private var vercel: Bool { entry.fieldID == VercelAccess.entry }
    private var vercelDefault: String? { vercel ? VercelAccess.required : nil }
    private var drive: GoogleDrivePurpose? { GoogleDrivePurpose(rawValue:entry.fieldID) }
    private var driveDefault: String? { drive?.required.sorted().joined(separator:", ") }
    private var storage: ComponentStorageProfile? {
        guard drive == nil, !reviewedService else { return nil }
        if let replacing { return ComponentStorageProfile.account(replacing) }
        return ComponentStorageProfile.connector(entry:entry.fieldID,choices:choices)
    }
    private var notion: Bool {
        NotionConnection.matches(entry: entry.fieldID, choices: choices) &&
            (replacing.map(NotionConnection.matches) ?? true)
    }
    private var serviceSource: ComponentServiceSource? { ComponentServiceSource.source(entry.fieldID) }
    private var reviewedService: Bool {
        serviceSource != nil || HostCapability.isEcosystemProfile(entry.fieldID) ||
            ReviewedAccountConsent.family(entry.fieldID) != nil ||
            item["connectors"]?[entry.fieldID]?.items("operations").contains {
                $0["execution"]?["profile"]?.fieldID.hasPrefix("oauth.v2.") == true
            } == true
    }
    private var manualScopes: [String] {
        guard let source = serviceSource, source.method != "oauth", let access, access.pairedCallbacks,
              !source.requiresNextcloudLogin,
              access.availability == nil || access.availability == "available",
              item["manifest"]?.fieldID == source.component, choices.count == 1,
              choice?.fieldID == source.id, choice?.text("origin") == source.origin,
              !browserRequired else { return [] }
        guard let replacing else { return access.manualScopes }
        guard replacing.text("origin") == source.origin, replacing.text("declaration") == source.id,
              replacing.text("method") == source.method else { return [] }
        return access.manualScopes.filter { replacing.strings("scopes").contains($0) }
    }
    private var validSecret: Bool {
        if let source = serviceSource {
            // A replacement cannot read the original principal from the catalog.
            // The host rechecks source-specific constraints against that principal.
            if replacing != nil { return ComponentAccountReview.validHTTPToken(secret) }
            return ManualConnectionPolicy.validSecret(secret,declaration:source.id,subject:draft.subject.trimmed)
        }
        if cloudflare { return CloudflareConnection.validToken(secret) }
        if notion { return NotionConnection.validToken(secret) }
        if let mail { return ManualConnectionPolicy.validSecret(secret, declaration:mail.rawValue, subject:draft.subject.trimmed) }
        if storage == .webdav { return ManualConnectionPolicy.validSecret(secret, declaration:"webdav", subject:draft.subject.trimmed) }
        return !secret.isEmpty
    }
    private var replacementLabel: String? {
        guard let replacing else { return nil }
        let choices = client.connections.filter {
            $0["installation"] == replacing["installation"] && $0["entry"] == replacing["entry"]
        }
        return client.sourceAccountTitle(replacing, in: choices)
    }

    private func recoveryName(_ id: UUID) -> String {
        guard let name = reauthorizationLabel, !name.trimmed.isEmpty else { return id.accountTag }
        let target = ComponentJSON.object(["id": .string(id.uuidString), "name": .string(name)])
        let peers = client.connections.filter {
            $0.fieldID != id.uuidString && $0["installation"] == item["id"] && $0["entry"] == entry["id"]
        }
        return ComponentConfiguration.choiceLabel(target, in: peers + [target])
    }

    private var dirty: Bool {
        !secret.isEmpty || selectedIdentity != .undecided || original.map { draft != $0 } == true
    }
    private var oauthMail: MailConsent? { MailConsent(rawValue:entry.fieldID) }
    private var offered: [String] {
        MailWidgetCounter.offered(by:item["connectors"]?[entry.fieldID],provider:entry.fieldID)
    }
    private var standard: Bool {
        ComponentAccountAccess.requiresStandardProfile(item["connectors"]?[entry.fieldID])
    }
    private var cloudflare: Bool { entry.fieldID == CloudflareConnection.entry }
    private var choice: ComponentJSON? {
        choices.count == 1 ? choices.first : choices.first { $0.fieldID == draft.declaration }
    }
    private var profile: ComponentJSON? {
        if vercel { return VercelAccess.profile(access,item:item) }
        guard (!standard && drive == nil) || item.isOfficial else { return nil }
        if cloudflare {
            guard item.isOfficial, access?.pairedCallbacks == true, access?.availability == "available",
                  let option = access?.profile(entry:entry.fieldID,choice:choice,standard:false),
                  CloudflareConnection.validProfile(option) else { return nil }
            return option
        }
        guard let profile = access?.profile(entry:entry.fieldID,choice:choice,standard:standard) else { return nil }
        if reviewedService {
            guard item.isOfficial, ReviewedAccountConsent(profile) != nil,
                  serviceSource == nil || serviceSource?.method == "oauth" else { return nil }
            if let family = ReviewedAccountConsent.family(entry.fieldID),
               profile.text("ecosystem") != family { return nil }
        }
        if let drive {
            guard replacing == nil, item["manifest"]?.fieldID == "google-drive",
                  !drive.offered(profile,connector:item["connectors"]?[entry.fieldID]).isEmpty else { return nil }
        }
        if entry.fieldID == "onedrive", storage != .onedrive || OneDriveConsent(profile) == nil { return nil }
        if let oauthMail {
            guard oauthMail.matches(choices), oauthMail.accepts(profile),
                  !oauthMail.google || (item.isOfficial && item["manifest"]?.fieldID == "email" &&
                    access?.pairedCallbacks == true && access?.availability == "available")
            else { return nil }
        }
        return profile
    }
    private var browserRequired: Bool {
        let origin = replacing?.text("origin") ?? choice?.text("origin") ?? draft.origin.trimmed
        let declaration = replacing?.text("declaration") ?? choice?.fieldID ?? draft.declaration
        return standard || access?.reserves(origin,entry:entry.fieldID,declaration:declaration) == true ||
            draft.browserRequired(entry:entry.fieldID,choices:choices,replacing:replacing)
    }
    private var verifiesIdentity: Bool {
        standard || (draft.method == "oauth" && profile?.flag("verifiesIdentity") == true)
    }
    private var blockedEndpoint: Bool {
        let endpoint = replacing?.text("endpoint") ??
            mail?.endpoint(draft.mailServer, privateNetwork:draft.privateNetwork) ?? draft.endpoint.trimmed
        return ComponentServiceSource.reserves(endpoint) || access?.reserves(endpoint) == true ||
            ComponentOAuthService.required(entry:"",declaration:"",origin:endpoint)
    }
    private var oauthScopes: [String] {
        if vercel { return VercelAccess.offered(profile,connector:item["connectors"]?[entry.fieldID]) }
        guard let profile else { return [] }
        if reviewedService { return profile.strings("scopes") }
        if let drive { return drive.offered(profile,connector:item["connectors"]?[entry.fieldID]) }
        if storage == .onedrive { return OneDriveConsent(profile)?.offered(by:item["connectors"]?[entry.fieldID]) ?? [] }
        if let oauthMail { return oauthMail.offered(profile,connector:item["connectors"]?[entry.fieldID]) }
        return profile.strings("scopes").filter { !MailWidgetCounter.optionalScopes.contains($0) }
    }
    private var unavailable: Bool {
        guard access != nil else { return false }
        if reviewedService {
            if let serviceSource, serviceSource.method != "oauth" {
                return reauthorizeConnection != nil || manualScopes.isEmpty
            }
            return replacing != nil || !browserRequired || profile == nil || oauthScopes.isEmpty
        }
        if cloudflare {
            if !CloudflareConnection.matches(choices) || standard { return true }
            if reauthorizeConnection != nil || browserRequired { return profile == nil || replacing != nil }
        }
        if entry.fieldID == "onedrive" || oauthMail != nil || vercel { return replacing != nil || oauthScopes.isEmpty }
        if standard || drive != nil { return profile == nil }
        if ComponentMailProfile(rawValue:entry.fieldID) != nil && mail == nil { return true }
        if entry.fieldID == "webdav" && storage != .webdav { return true }
        if entry.fieldID == NotionConnection.declaration && !notion { return true }
        if replacing != nil { return browserRequired || blockedEndpoint }
        return browserRequired && choices.count == 1 && oauthScopes.isEmpty
    }
    private var fields: [String:ComponentJSON]? {
        guard access != nil, !unavailable, !blockedEndpoint, !browserRequired || draft.method == "oauth" else { return nil }
        if storage == .onedrive, OneDriveConsent(profile)?.allows(draft.scopes) != true { return nil }
        if let oauthMail, !oauthMail.valid(draft.scopes,profile:profile) { return nil }
        guard selectedIdentity.permits(identities),
              var result = draft.fields(installation:item.fieldID,entry:entry.fieldID,choices:choices,replacing:replacing,
            allowedOAuthScopes:oauthScopes,standard:standard,verifiesIdentity:verifiesIdentity,
            manualScopes:manualScopes,reviewedProfile:reviewedService ? profile : nil),
            ComponentSignInIdentity.attach(selectedIdentity.id,recovery:reauthorizeConnection,profile:profile,to:&result)
        else { return nil }
        return result
    }
    private var identities: [ComponentSignInIdentity] {
        guard verifiesIdentity, replacing == nil, reauthorizeConnection == nil else { return [] }
        return ComponentSignInIdentity.choices(profile)
    }
    private var busy: Bool { client.busy || signIn != nil || saving }
    private var stale: Bool {
        // During a catalog refresh the presentation owner may temporarily
        // retain an existing sheet. Never advance the draft's revision.
        (finish != nil || client.revision != nil) && client.revision != revision
    }
    private var workspaceID: ComponentJSON? {
        guard client.revision == revision, client.installations.contains(item),
              let channel = workspace.componentAccountChannel, let id = client.catalog?["workspaceID"],
              let uuid = UUID(uuidString:id.stringValue ?? ""),
              workspace.currentWorkspaceID == uuid || (channel == .local && workspace.currentWorkspaceID == nil),
              channel == .local || access?.pairedCallbacks == true else { return nil }
        return id
    }
    private func requestClose() {
        guard !busy, !closed, !confirmDiscard else { return }
        if dirty { confirmDiscard = true } else { close() }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        signIn?.cancel()
        secret = ""
        if let finish { finish() } else { dismiss() }
    }

    var body: some View {
        if replacing == nil, serviceSource?.requiresNextcloudLogin == true {
            NextcloudAccountEditor(workspace:workspace,client:client,revision:revision,item:item,
                                   entry:entry.fieldID,recovery:reauthorizeConnection,connected:connected,finish:finish)
        } else if replacing == nil, GitHubSignIn.matches(item,entry:entry.fieldID) {
            GitHubAccountEditor(workspace:workspace,client:client,revision:revision,item:item,
                                recovery:reauthorizeConnection,label:reauthorizationLabel,
                                connected:connected,finish:finish)
        } else {
            accountForm
        }
    }

    private var accountForm: some View {
        VStack(alignment:.leading,spacing:12) {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        ComponentLabel(item: item)
                        if reviewedService {
                            Text(verbatim:item.sourceTitle(entry)).desktopUIFont(.headline)
                        }
                        if entry.fieldID == "trakt", item["manifest"]?.fieldID == "movies" {
                            Text(L10n.text("Aides uses Trakt but is not endorsed or certified by Trakt."))
                                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                        }
                        Text(verbatim: workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    DesktopSectionHeader(reauthorizeConnection != nil ? L10n.text("Sign in again") :
                        replacing == nil ? L10n.text("Connect account") : L10n.text("Replace credential"))
                }
                if let reauthorizeConnection {
                    let name = recoveryName(reauthorizeConnection)
                    Text(L10n.text("Sign in with the account for connection \(name). Review its permissions before continuing."))
                        .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                } else if !identities.isEmpty {
                    ComponentSignInIdentityPicker(choices:identities,selected:$selectedIdentity)
                }
                if access == nil {
                    if error == nil {
                        ProgressView(L10n.text("Checking account options…")).controlSize(.small)
                    }
                } else if unavailable {
                    if !reviewedService {
                        Text(verbatim:oauthMail?.title ?? choice?.text("origin") ?? entry.fieldID).desktopUIFont(.callout)
                    }
                    if oauthMail != nil, profile != nil, oauthScopes.isEmpty {
                        Text(L10n.text("This installation and the host have no compatible mail permissions. Check for updates and reload."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal:false,vertical:true)
                    } else if vercel {
                        Text(VercelAccess.unavailable(access?.availability)).desktopUIFont(.callout)
                            .foregroundStyle(DesktopWarning()).fixedSize(horizontal:false,vertical:true)
                    } else { signInUnavailable }
                } else if reviewedService {
                    if profile?.flag("standard") == true, let notice = access?.refreshNotice {
                        Text(notice).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                    ServiceAccountForm(source:serviceSource,profile:profile,replacing:replacing,
                        scopes:browserRequired ? oauthScopes : manualScopes,draft:$draft,secret:$secret,
                        replacementLabel: replacementLabel)
                    if GroupSourceConsent.isHealth(entry.fieldID) {
                        HealthSourceConsent(entry: entry.fieldID, scopes: draft.scopes, accepted: $draft.healthDisplayConsent)
                    }
                    if blockedEndpoint { signInUnavailable }
                    if !browserRequired { expiration }
                } else if vercel {
                    VercelConsent(scopes:oauthScopes,draft:$draft)
                } else if let mail {
                    ComponentMailForm(profile:mail,replacing:replacing,draft:$draft,secret:$secret,offered:offered,
                                      reservedEndpoint:blockedEndpoint, replacementLabel:replacementLabel)
                    expiration
                } else if notion {
                    ComponentNotionAccount(replacing: replacing, draft: $draft, secret: $secret, replacementLabel: replacementLabel)
                    expiration
                } else if cloudflare {
                    CloudflareAccountForm(replacing:replacing,recovery:reauthorizeConnection != nil || browserRequired,
                                          offered:oauthScopes,availability:access?.availability,draft:$draft,secret:$secret,
                                          replacementLabel:replacementLabel)
                    if draft.method == "token" { expiration }
                } else if let storage {
                    ComponentStorageForm(profile:storage,replacing:replacing,oauthScopes:oauthScopes,draft:$draft,secret:$secret,
                                         oneDrive:OneDriveConsent(profile),
                                         verifiesIdentity:verifiesIdentity, reservedEndpoint:blockedEndpoint, replacementLabel:replacementLabel)
                    if storage == .webdav { expiration }
                } else {
                    genericAccount
                }
                if let error { Text(error).desktopUIFont(.callout).foregroundStyle(DesktopWarning()) }
            }.formStyle(.desktopSettings).disabled(busy || stale)
            if signIn != nil {
                ProgressView(verifying ? L10n.text("Verifying sign-in on the workspace host…") :
                    L10n.text("Waiting for browser sign-in…")).controlSize(.small).desktopUIFont(.callout)
            }
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel")) {
                    if let signIn { signIn.cancel(); return }
                    requestClose()
                }.keyboardShortcut(.cancelAction).disabled(busy && signIn == nil)
                if (access == nil && error != nil) || unavailable {
                    Button(L10n.text("Reload")) {
                        secret = ""
                        access = nil
                        reload = UUID()
                    }.disabled(busy)
                } else if browserRequired || draft.method == "oauth" {
                    Button(L10n.text("Sign in with browser")) { startSignIn() }
                        .buttonStyle(.desktopFlatProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || workspaceID == nil || profile == nil || fields == nil)
                } else {
                    Button(replacing == nil ? L10n.text("Connect") : L10n.text("Replace credential"),
                           role: replacing == nil ? nil : .destructive) { connect() }
                        .keyboardShortcut(replacing == nil ? KeyboardShortcut.defaultAction : nil)
                        .disabled(busy || workspaceID == nil || !validSecret || fields == nil)
                }
            }
        }
        .padding(12)
        .accountPanel(inline: finish != nil)
        .background { WorkspaceWindowAnchor(owner: signInOwner) }
        .preference(key: SettingsDraftKey.self, value: dirty)
        .preference(key: SettingsBusyKey.self, value: busy || confirmDiscard)
        .managementFocusRestore(coveredBy: confirmDiscard)
        .accountEditorExit(inline: finish != nil, blocked: busy || confirmDiscard, dirty: dirty, requestClose: requestClose)
        .alert(L10n.text("Discard unsaved changes?"), isPresented:$confirmDiscard) {
            Button(L10n.text("Keep editing"), role:.cancel) {}.keyboardShortcut(.defaultAction)
            Button(L10n.text("Discard changes"), role:.destructive) { close() }
        } message: {
            Text(ccText("Your unsaved account details and permissions will be discarded.",
                        "将放弃尚未保存的账户资料和权限选择。"))
        }
        .onAppear {
            guard original == nil else { return }
            defer { original = draft }
            if reauthorizeConnection != nil, let reauthorizationLabel, draft.name.isEmpty {
                draft.name = reauthorizationLabel
            }
            if let replacing {
                if serviceSource != nil { draft.declaration = replacing.text("declaration") }
                draft.scopeText = replacing.strings("scopes").joined(separator:", ")
                draft.method = replacing.text("method")
            } else if choices.count == 1 && draft.declaration.isEmpty {
                draft.declaration = choices[0].fieldID
                if let serviceSource { draft.prepareService(serviceSource) }
                else if browserRequired { draft.method = "oauth" }
                if let vercelDefault {
                    draft.scopeText = vercelDefault
                } else if let driveDefault {
                    draft.scopeText = driveDefault
                } else if notion {
                    draft.scopeText = NotionConnection.required
                } else if cloudflare {
                    draft.selectCloudflareMethod(reauthorizeConnection != nil || browserRequired ? "oauth" : "token")
                } else if let storage {
                    draft.method = storage.method
                    draft.scopeText = storage.required
                } else if let mail {
                    draft.method = "appPassword"
                    if !mail.preset { draft.mailServer.port = mail.sending ? "465" : "993" }
                }
            }
        }
        .task(id:reload) { await loadOptions() }
        .onChange(of: ChatSession(workspace)) { close() }
        .onChange(of: workspace.componentAccountChannel) { close() }
        .onChange(of: !busy && stale) {
            guard !busy, stale, !closed else { return }
            secret = ""
            guard CenterAreaStatus.current(item, in: client)?.canJoinArea == true,
                  replacing == nil, reauthorizeConnection == nil else { close(); return }
            error = L10n.text("Access changed or the host is unavailable. Close and review again.")
        }
        .onChange(of:verifiesIdentity) { _,verified in
            if verified { draft.subject = ""; secret = "" }
        }
        .onChange(of:selectedIdentity) { old,new in
            let prior = identities.first { $0.id == old.id }?.name
            if draft.name.isEmpty || draft.name == prior {
                draft.name = identities.first { $0.id == new.id }?.name ?? ""
            }
            draft.healthDisplayConsent = false
            draft.scopeText = vercelDefault ?? driveDefault ?? storage?.required ?? ""
            error = nil
        }
        .onChange(of:draft.declaration) { _,_ in selectedIdentity = .undecided }
        .onChange(of:draft.subject) { _,_ in secret = "" }
        .onDisappear { signIn?.cancel(); secret = "" }
    }

    private func loadOptions() async {
        guard access == nil else { return }
        error = nil
        #if DEBUG
        if workspace.isPreview {
            access = ComponentAccountAccess(pairedCallbacks:true,profiles:[])
            return
        }
        #endif
        do {
            guard let channel = workspace.componentAccountChannel, let id = client.catalog?["workspaceID"]
            else { throw ComponentAccountAccess.Failure.offline }
            let options = try await ComponentAccountAccess.discover(client:client,installation:item.fieldID,
                entry:entry.fieldID,workspace:id,local:channel == .local,standard:standard || reviewedService)
            try Task.checkCancellation()
            guard workspace.componentAccountChannel == channel else { throw ComponentAccountAccess.Failure.expired }
            access = options
            if reviewedService, reauthorizeConnection == nil, replacing == nil,
               draft.scopeText.isEmpty, original?.scopeText.isEmpty == true,
               let initial = GroupSourceConsent.initialScope(entry.fieldID, offered:browserRequired ? oauthScopes : manualScopes) {
                draft.scopeText = initial
                original?.scopeText = initial
            }
            if let reauthorizeConnection, reviewedService, let choice, profile != nil,
               draft.scopeText.isEmpty, original?.scopeText.isEmpty == true {
                let previous = GroupSourceChoice.restoreScopes(reauthorizeConnection, installation: item.fieldID,
                    entry: entry.fieldID, origin: choice.text("origin"), rows: client.connections, offered: oauthScopes)
                draft.scopeText = previous.joined(separator: ", ")
                original?.scopeText = draft.scopeText
            }
            if let replacing, serviceSource != nil {
                // A route withdrawn by the host can no longer be reselected.
                let prior = replacing.strings("scopes").filter { options.manualScopes.contains($0) }
                draft.scopeText = prior.joined(separator:", ")
                original?.scopeText = draft.scopeText
            }
        } catch {
            guard !Task.isCancelled else { return }
            switch error {
            case ServerError.response(401,_), ServerError.response(403,_), ServerError.response(409,_), ServerError.response(429,_),
                 is ComponentAccountAccess.Failure, is URLError, is CancellationError:
                self.error = ComponentAccountAccess.Failure.message(error,browser:true)
            default: self.error = L10n.text("Unable to load account options. Reload and try again.")
            }
        }
    }

    @ViewBuilder private var expiration: some View {
        Toggle(L10n.text("Limit access time"),isOn:$draft.limited).toggleStyle(.switch)
        if draft.limited { DatePicker(L10n.text("Expires"),selection:$draft.expiry).desktopSelectionControl() }
    }

    private var unavailableExplanation: String {
        let status = access?.availability
        if reviewedService {
            if entry.fieldID == "youtubepublic", item["manifest"]?.fieldID == "youtube" {
                return L10n.text("YouTube search needs an approved project and the official component. Ask the operator to check host approval. Do not enter a personal API key.")
            }
            if entry.fieldID == "xero", item["manifest"]?.fieldID == "xero",
               !XeroAppLink.isEnabled || status == "missingReview" {
                return XeroConsent.unavailable
            }
            if entry.fieldID == "trakt", item["manifest"]?.fieldID == "movies",
               !TraktAppLink.isEnabled || status == "missingReview" {
                return L10n.text("Trakt sign-in requires an approved app and a verified link to this Mac. Once available, update Aides on this Mac and the workspace host, then reload account options.")
            }
            if entry.fieldID == "hubspot", status == "missingReview" {
                return ccText("HubSpot requires an approved sign-in service and reviewed read-only tools. Ask your workspace administrator to check both.",
                              "HubSpot 需要获准的登录服务和已审核的只读工具，请联系工作区管理员检查两项配置。")
            }
            if status == "missingReview" { return ExternalServiceState.notApproved.message }
            if blockedEndpoint {
                return L10n.text("This address belongs to a different service. Enter the approved instance address.")
            }
            if !item.isOfficial && serviceSource?.method != "token" && serviceSource?.method != "appPassword" {
                return L10n.text("Install the official component before signing in to this service.")
            }
            if status == nil || status == "available" {
                return L10n.text("The workspace host has no compatible approval for this source. Check for updates or ask the administrator to review access.")
            }
        }
        return drive?.unavailable(status) ?? ComponentAccountAccess.Failure.unavailable(
            standard:standard,status:status ?? (standard ? access?.profileStatus : nil))
    }
    private var signInUnavailable: some View {
        Text(unavailableExplanation)
            .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal:false,vertical:true)
    }

    @ViewBuilder private var genericAccount: some View {
        if let replacing {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: replacementLabel ?? replacing.fieldName)
                Text(verbatim: replacing.accountDetail).desktopUIFont(.callout)
                Text(L10n.text("Use the same account and keep or reduce its scopes. Review bindings in every Area before using them again."))
                    .desktopUIFont(.callout)
            }
        } else {
            if verifiesIdentity, let profile {
                if standard {
                    Text(verbatim:ComponentAccountAccess.title(profile,language:DesktopLocalization.shared.language))
                        .desktopUIFont(.headline)
                }
                if standard, let external = ComponentAccountAccess.externalScope(profile) {
                    LabeledContent(L10n.text("Service permission")) {
                        Text(verbatim:external).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    }.desktopUIFont(.callout)
                }
                if standard, let notice = access?.refreshNotice {
                    Text(notice).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        .fixedSize(horizontal:false,vertical:true)
                }
                let issuer = profile["issuer"]?.stringValue ?? URL(string:profile.text("authorizationURL"))?.host ?? profile.text("origin")
                Text(L10n.text("Sign in at \(issuer). Aides uses the account name only as a label."))
                    .desktopUIFont(.callout)
            }
            DesktopEditableField(L10n.text("Account name"), text: $draft.name, kind: .name)
            if !choices.isEmpty && !verifiesIdentity {
                DesktopEditableField(L10n.text("Account ID or username"), text: $draft.subject)
            }
            if choices.isEmpty {
                DesktopEditableField(L10n.text("Service origin"), text: $draft.origin, placeholder: "https://api.example.com")
                    .onChange(of:draft.origin) { _,_ in secret = "" }
            } else if browserRequired, choices.count == 1 {
                if !verifiesIdentity || choices[0]["origin"] != profile?["issuer"] {
                    Text(verbatim:choices[0].text("origin")).desktopUIFont(.callout)
                }
            } else { service }
        }
        if browserRequired && oauthScopes.isEmpty {
            signInUnavailable
        } else if browserRequired || draft.method == "oauth" {
            Text(L10n.text("Choose permissions, then sign in using the browser on this Mac."))
                .desktopUIFont(.callout)
            if let drive {
                GoogleDriveConsent(purpose:drive,offered:oauthScopes,draft:$draft)
            } else if let oauthMail, let profile {
                MailConsentForm(route:oauthMail,host:profile,scopes:oauthScopes,
                                recovery:reauthorizeConnection != nil,draft:$draft)
            } else {
                ForEach(oauthScopes,id:\.self) { scope in
                    Toggle(isOn:Binding(get:{ draft.scopes.contains(scope) },set:{ enabled in
                        var selected = Set(draft.scopes)
                        if enabled { selected.insert(scope) } else { selected.remove(scope) }
                        draft.scopeText = selected.sorted().joined(separator:", ")
                    })) {
                        Text(standard ? L10n.text("Read service data in this component’s view") : scope)
                    }.toggleStyle(.switch)
                }
            }
        } else if !choices.isEmpty || replacing != nil {
            DesktopEditableField(L10n.text("Scopes, separated by commas"), text: $draft.scopeText)
            expiration
        }
        if blockedEndpoint {
            signInUnavailable
        } else if !browserRequired, draft.method != "oauth",
                  replacing != nil || choices.isEmpty || !draft.declaration.isEmpty {
            DesktopEditableField(draft.method == "token" ? L10n.text("Access token") : L10n.text("App-specific password"),
                                 text: $secret, secure: true)
        }
    }

    @ViewBuilder private var service: some View {
        let destinations = choices.map { $0.updating("name", .string($0.text("origin"))) }
        let services = [DesktopOption("", L10n.text("None"))] + destinations.map {
            DesktopOption($0.fieldID, ComponentConfiguration.choiceLabel($0, in: destinations))
        }
        DesktopPicker(L10n.text("Service origin"), selection: $draft.declaration, options: services)
            .onChange(of:draft.declaration) { _,_ in
                secret = ""
                draft.method = browserRequired ? "oauth" : "token"
                draft.limited = false
                draft.scopeText = ""
                draft.endpoint = ""
                draft.privateNetwork = false
            }
        if !browserRequired, !draft.declaration.isEmpty {
            connectionMethod
        }
    }

    @ViewBuilder private var connectionMethod: some View {
        let methods = [
            DesktopOption("token", L10n.text("Access token")),
            DesktopOption("appPassword", L10n.text("App-specific password"))
        ] + (oauthScopes.isEmpty ? [] : [DesktopOption("oauth", "OAuth")])
        DesktopPicker(L10n.text("Connection method"), selection: $draft.method, options: methods)
            .onChange(of:draft.method) { old,new in
                secret = ""
                if old == "oauth" || new == "oauth" {
                    draft.endpoint = ""
                    draft.privateNetwork = false
                    draft.scopeText = ""
                    draft.limited = false
                }
            }
        if draft.method != "oauth" { customEndpoint }
    }

    @ViewBuilder private var customEndpoint: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup(L10n.text("Custom endpoint (optional)")) {
                DesktopEditableField(L10n.text("Service origin"), text: $draft.endpoint)
                    .onChange(of:draft.endpoint) { _,_ in draft.privateNetwork = false; secret = "" }
                if !draft.endpoint.trimmed.isEmpty {
                    Toggle(L10n.text("Allow this private network endpoint"),isOn:$draft.privateNetwork).toggleStyle(.switch)
                }
            }
            if !draft.endpoint.trimmed.isEmpty {
                Text(verbatim:draft.endpoint.trimmed).desktopUIFont(.callout).textSelection(.enabled)
            }
        }
    }

    private func startSignIn() {
        guard !busy else { return }
        error = nil
        let presentation = AppLinkBrowser.Presentation(signInOwner)
        signIn = Task {
            defer { signIn = nil; verifying = false }
            do {
                guard draft.method == "oauth", replacing == nil, let profile, let id = workspaceID,
                      var payload = fields, client.installations.contains(item) else { throw ServerError.invalidResponse }
                payload["workspaceID"] = id
                var receipt: UUID?
                let authorized = try await client.signIn(payload,at:revision,
                    profile:access?.pairedCallbacks == true ? profile : nil,
                    session:try ComponentOAuthSession.capture(workspace,id:id),
                    presentation:presentation, exchanging:{ verifying = true }, connected: { receipt = $0 }) { NSWorkspace.shared.open($0) }
                try Task.checkCancellation()
                if authorized, let receipt {
                    connected(receipt)
                    close()
                }
                else { error = L10n.text("Authorization denied.") }
            } catch is ComponentSignInIdentity.Mismatch {
                error = L10n.text("The browser account did not match your selection. Sign in with the selected account or choose Add another account.")
            } catch {
                if !Task.isCancelled { self.error = ComponentAccountAccess.Failure.message(error,browser:true) }
            }
        }
    }

    private func connect() {
        guard !busy else { return }
        let session = ChatSession(workspace)
        saving = true
        error = nil
        Task {
            defer { saving = false; secret = "" }
            do {
                guard !browserRequired, draft.method != "oauth", let id = workspaceID, validSecret,
                      var payload = fields, client.installations.contains(item),
                      replacing.map(client.connections.contains) ?? true else { throw ServerError.invalidResponse }
                // Only the original, local HTTP form predates workspaceID.
                if access?.pairedCallbacks == true || !choices.isEmpty || replacing != nil { payload["workspaceID"] = id }
                payload["secret"] = .string(secret)
                secret = ""
                let result = try await client.change(replacing == nil ? "connect" : "rotateAccount",payload,at:revision)
                guard session == ChatSession(workspace), !Task.isCancelled, !closed else { return }
                guard let receipt = UUID(uuidString: result.text("connection")),
                      replacing.map({ $0.fieldID == receipt.uuidString }) ?? true else {
                    throw ComponentAccountAccess.Failure.unknownResult
                }
                connected(receipt)
                close()
            } catch { self.error = ComponentAccountAccess.Failure.message(error,browser:false) }
        }
    }
}

#if DEBUG
extension ComponentAccountEditor {
    init(preview workspace: Workspace, client: ComponentClient, item: ComponentJSON, entry: ComponentJSON,
         draft: ComponentAccountDraft, profiles: [ComponentJSON], identity: UUID? = nil, availability: String? = nil) {
        self.init(workspace:workspace,client:client,revision:1,item:item,entry:entry)
        _draft = ViewState(initialValue:draft)
        _selectedIdentity = ViewState(initialValue:identity.map(ComponentSignInIdentity.Target.existing) ?? .undecided)
        _access = ViewState(initialValue:ComponentAccountAccess(pairedCallbacks:true,profiles:profiles,availability:availability))
    }
}
#endif
