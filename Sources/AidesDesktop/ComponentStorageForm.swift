import AidesCore
import SwiftUI

extension ComponentStorageProfile {
    func label(_ scope: String) -> String {
        if self == .googledrive {
            switch scope {
            case "drive.list": return L10n.text("Browse authorized Google Drive items")
            case "drive.read": return L10n.text("Download and preview files")
            case "drive.export": return L10n.text("Export supported Google documents")
            case "drive.write": return L10n.text("Upload new files")
            default: return scope
            }
        }
        return switch scope {
        case "drive.read", "dav.list": L10n.text("Browse the selected folder")
        case "drive.download", "dav.read": L10n.text("Download and preview files")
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
    var verifiesIdentity = false

    var body: some View {
        Section {
            Text(verbatim:profile.title).desktopUIFont(.headline)
            if let replacing {
                Text(verbatim:replacing.fieldName + " · " + String(replacing.fieldID.prefix(8)))
                Text(L10n.text("Use the same account and keep or reduce its scopes. Review bindings in every Area before using them again."))
                    .desktopUIFont(.callout)
            } else {
                TextField("",text:$draft.name).desktopInput(label:L10n.text("Account name"))
                if profile == .onedrive { microsoft } else { webDAV }
            }
            if profile == .webdav {
                SecureField("",text:$secret).desktopInput(label:L10n.text("App-specific password"))
            }
        }
        Section {
            ForEach(profile.permissions.filter { replacing?.strings("scopes").contains($0) ?? true },id:\.self) { scope in
                Toggle(profile.label(scope),isOn:Binding(get:{ draft.scopes.contains(scope) },set:{ enabled in
                    var selected = Set(draft.scopes)
                    if enabled { selected.insert(scope) } else { selected.remove(scope) }
                    draft.scopeText = profile.permissions.filter { selected.contains($0) &&
                        profile.prerequisites($0).isSubset(of:selected) }.joined(separator:", ")
                })).toggleStyle(.switch).help(scope)
                    .disabled(scope == profile.required || !profile.prerequisites(scope).isSubset(of:draft.scopes) ||
                        (profile == .onedrive && !oauthScopes.contains(scope)))
            }
        } header: {
            DesktopSectionHeader(L10n.text("Account permissions"))
        }
    }

    @ViewBuilder private var microsoft: some View {
        Text(L10n.text("Sign in separately from Outlook. Microsoft grants drive access. Select a single folder when binding this account to an Area."))
            .desktopUIFont(.callout)
        if !oauthScopes.contains(profile.required) {
            Text(L10n.text("OneDrive sign-in is unavailable on this host. A registered Microsoft client is required."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
        if verifiesIdentity {
            Text(L10n.text("Aides will verify your Microsoft account after sign-in."))
                .desktopUIFont(.caption).foregroundStyle(.secondary)
        } else if oauthScopes.contains(profile.required) {
            TextField("",text:$draft.subject,prompt:Text(verbatim:"tenant-uuid:user-id"))
                .desktopInput(label:L10n.text("Microsoft tenant ID and user ID"))
            Text(L10n.text("Enter the lowercase tenant UUID, a colon and the Graph user ID. Sign in with that same account."))
                .desktopUIFont(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var webDAV: some View {
        Text(L10n.text("Name this connection for its folder. Use a separate connection for each WebDAV root."))
            .desktopUIFont(.callout)
        TextField("",text:$draft.subject).desktopInput(label:L10n.text("WebDAV username"))
            .onChange(of:draft.subject) { secret = "" }
        TextField("",text:$draft.endpoint,prompt:Text(verbatim:"https://dav.example.org:8443/Work/"))
            .desktopInput(label:L10n.text("HTTPS folder address"))
            .onChange(of:draft.endpoint) { draft.privateNetwork = false; secret = "" }
        Toggle(L10n.text("Allow this private network endpoint"),isOn:$draft.privateNetwork)
            .toggleStyle(.switch).disabled(draft.endpoint.trimmed.isEmpty).onChange(of:draft.privateNetwork) { secret = "" }
        if !draft.endpoint.trimmed.isEmpty {
            if ComponentStorageProfile.validDAVRoot(draft.endpoint.trimmed,privateNetwork:draft.privateNetwork) {
                Text(verbatim:draft.endpoint.trimmed).desktopUIFont(.callout).textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
            } else {
                Text(L10n.text("Check the HTTPS folder URL and network setting. Encode spaces as %20 and omit credentials, queries and fragments."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
            }
        }
    }
}
