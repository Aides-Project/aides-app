import AidesCore
import SwiftUI

extension ComponentStorageProfile {
    /// Scope identifiers overlap across providers. Resolve them only in the
    /// declared service and purpose, retaining unknown grants verbatim.
    static func scopeSummary(_ scopes: [String], entry: String, declaration: String,
                             method: String, origin: String? = nil) -> String {
        let names: [String]
        if entry == declaration, let purpose = GoogleDrivePurpose(rawValue:entry),
           method == "oauth", origin == nil || origin == purpose.origin {
            names = scopes.map(purpose.permissionLabel)
        } else if entry == declaration, let profile = Self(rawValue:entry),
                  method == profile.method, origin == nil || origin == profile.origin {
            names = scopes.map(profile.label)
        } else {
            return scopes.joined(separator:", ")
        }
        return names.joined(separator: "\n")
    }

    func label(_ scope: String) -> String {
        guard permissions.contains(scope) else { return scope }
        if self == .googledrive { return GoogleDrivePurpose.view.permissionLabel(scope) }
        return switch scope {
        case "account_info.read": L10n.text("Verify your Dropbox account and home namespace")
        case "files.content.write": L10n.text("Upload, replace, rename and move files, and create folders")
        case "drive.read", "dav.list", "files.metadata.read": L10n.text("Browse the selected folder")
        case "drive.download", "dav.read", "files.content.read": L10n.text("Download and preview files")
        case "drive.write": L10n.text("Create folders, rename and move items")
        case "drive.upload": L10n.text("Upload new files")
        case "dav.create": L10n.text("Create folders, copy files and upload new files with read access")
        case "dav.replace": L10n.text("Replace files after checking the version")
        case "dav.move": L10n.text("Move and rename files")
        case "drive.sync", "dav.sync": L10n.text("Refresh recent changes in the background")
        case "drive.agent", "dav.agent": L10n.text("Allow selected storage actions in Chat")
        case "dav.local": L10n.text("Share approved file details with local models")
        case "dav.cloud": L10n.text("Share approved file details with cloud models")
        default: scope
        }
    }
}

struct ComponentStorageForm: View {
    let profile: ComponentStorageProfile
    let replacing: ComponentJSON?
    let oauthScopes: [String]
    @Binding var draft: ComponentAccountDraft
    @Binding var secret: String
    var oneDrive: OneDriveConsent?
    var verifiesIdentity = false
    var reservedEndpoint = false
    var replacementLabel: String?

    var body: some View {
        Section {
            if let replacing {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: replacementLabel ?? replacing.fieldName)
                    Text(L10n.text("Use the same account and keep or reduce its scopes. Review bindings in every Area before using them again."))
                        .desktopUIFont(.callout)
                }
            } else {
                DesktopEditableField(L10n.text("Account name"), text: $draft.name)
                if profile == .onedrive { microsoft } else { webDAV }
            }
            if profile == .webdav {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("Use a revocable app password restricted to this folder. Test the connection to verify access to the root."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                    DesktopEditableField(L10n.text("App-specific password"), text: $secret, secure: true)
                        .disabled(reservedEndpoint || (replacing == nil && !profile.accepts(draft)))
                    if !secret.isEmpty && !ManualConnectionPolicy.validSecret(secret, declaration:"webdav", subject:draft.subject.trimmed) {
                        Text(L10n.text("Check the password length and remove any surrounding spaces or line breaks."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                    }
                }
            }
        } header: {
            DesktopSectionHeader(profile.title)
        }
        Section {
            let offered = profile == .onedrive ? oauthScopes : profile.permissions
            ForEach(offered.filter { replacing?.strings("scopes").contains($0) ?? true },id:\.self) { scope in
                Toggle(profile.label(scope),isOn:Binding(get:{ draft.scopes.contains(scope) },set:{ enabled in
                    var selected = Set(draft.scopes)
                    if enabled { selected.insert(scope) } else { selected.remove(scope) }
                    draft.scopeText = offered.filter { selected.contains($0) &&
                        profile.prerequisites($0).isSubset(of:selected) }.joined(separator:", ")
                })).toggleStyle(.switch).help(scope)
                    .disabled(scope == profile.required || !profile.prerequisites(scope).isSubset(of:draft.scopes))
            }
            if profile == .onedrive, let oneDrive {
                if oneDrive.allows(draft.scopes) {
                    LabeledContent(L10n.text("Microsoft permissions")) {
                        Text(verbatim:OneDriveConsent.requested(draft.scopes).sorted().joined(separator:", "))
                            .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    }.desktopUIFont(.callout)
                } else {
                    Text(L10n.text("This permission combination is unavailable. Aides won’t request broader access automatically."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Account permissions"))
        }
    }

    @ViewBuilder private var microsoft: some View {
        Text(L10n.text("OneDrive and Outlook require separate sign-ins. Microsoft grants drive access. Aides limits each Area binding to one folder."))
            .desktopUIFont(.callout)
        if !oauthScopes.contains(profile.required) {
            Text(L10n.text("OneDrive sign-in is unavailable on this host. A registered Microsoft client is required."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
        if verifiesIdentity {
            Text(L10n.text("Aides will verify your Microsoft account after sign-in."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        } else if oauthScopes.contains(profile.required) {
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(L10n.text("Microsoft tenant ID and user ID"), text: $draft.subject,
                                     placeholder: "tenant-uuid:user-id")
                Text(L10n.text("Enter the lowercase tenant UUID, a colon and the Graph user ID. Sign in with that same account."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
    }

    @ViewBuilder private var webDAV: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text("Name this connection for its folder. Use a separate connection for each WebDAV root."))
                .desktopUIFont(.callout)
            DesktopEditableField(L10n.text("WebDAV username"), text: $draft.subject)
                .onChange(of:draft.subject) { secret = "" }
        }
        DesktopEditableField(L10n.text("HTTPS folder address"), text: $draft.endpoint,
                             placeholder: "https://dav.example.org:8443/Work/")
            .onChange(of:draft.endpoint) { draft.privateNetwork = false; secret = "" }
        VStack(alignment: .leading, spacing: 6) {
            Toggle(L10n.text("Allow this private network endpoint"),isOn:$draft.privateNetwork)
                .toggleStyle(.switch).disabled(draft.endpoint.trimmed.isEmpty).onChange(of:draft.privateNetwork) { secret = "" }
            if !draft.endpoint.trimmed.isEmpty {
                if reservedEndpoint {
                    Text(L10n.text("This service requires its own sign-in. Enter a WebDAV folder address instead."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                } else if !ComponentStorageProfile.validDAVRoot(draft.endpoint.trimmed, privateNetwork: draft.privateNetwork) {
                    Text(L10n.text("Check the HTTPS folder URL and network setting. Encode spaces as %20 and omit credentials, queries and fragments."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
            }
        }
    }
}
