import AidesCore
import Foundation
import SwiftUI

extension GoogleDrivePurpose {
    var title: String {
        self == .view ? ccText("Google Drive files", "Google 云端硬盘文件") :
            ccText("Google Drive for local agents", "供本地智能体使用的 Google 云端硬盘")
    }

    func unavailable(_ status: String?) -> String {
        if status == "untrustedComponent" {
            return L10n.text("Install the official Google Drive component to connect this account.")
        }
        guard let status else {
            return ComponentAccountAccess.Failure.message(ComponentAccountAccess.Failure.upgrade, browser:true)
        }
        if status != "missingReview" {
            return ComponentAccountAccess.Failure.unavailable(standard:false,status:status)
        }
        return self == .view
            ? L10n.text("Google Drive sign-in is unavailable. The host has no approved Drive API configuration for files.")
            : L10n.text("Google Drive Agent is unavailable. The host needs an approved AI client and Drive MCP access.")
    }

    func permissionLabel(_ scope: String) -> String {
        switch (self, scope) {
        case (.view, "drive.list"): L10n.text("Browse authorized Google Drive items")
        case (.view, "drive.read"): L10n.text("Preview and download files")
        case (.view, "drive.export"): L10n.text("Export supported Google documents")
        case (.view, "drive.write"): L10n.text("Upload new copies without replacing files")
        case (.agent, "drive.list"): L10n.text("Search eligible files and review metadata")
        case (.agent, "drive.agent"): L10n.text("Use Google Drive MCP for selected tasks")
        case (.agent, "drive.local"): L10n.text("Share results only with a local model")
        case (.agent, "drive.read"): L10n.text("Read approved text excerpts")
        default: scope
        }
    }

    func validProfile(_ profile: ComponentJSON) -> Bool {
        profile.fieldID == rawValue && profile.text("origin") == origin &&
            profile.text("declaration") == rawValue && profile.text("drivePurpose") == rawValue &&
            profile.text("callbackPath") == "/oauth/" + rawValue &&
            profile.text("issuer") == "https://accounts.google.com" &&
            profile.text("authorizationURL") == "https://accounts.google.com/o/oauth2/v2/auth" &&
            profile.flag("verifiesIdentity") && !profile.flag("standard") &&
            (profile["scopes"] == .array(scopes.sorted().map(ComponentJSON.string)) ||
             profile["scopes"] == .array(required.sorted().map(ComponentJSON.string))) &&
            profile["externalScopes"] == .array(Self.providerScopes.map(ComponentJSON.string))
    }

    /// The trusted host validates the signed package. The editor can further
    /// narrow the consent to operations present in this installed version.
    func offered(_ profile: ComponentJSON, connector: ComponentJSON?) -> [String] {
        guard validProfile(profile), let connector,
              connector["connections"] == .array([.object(["id":.string(rawValue),"origin":.string(origin)])])
        else { return [] }
        let operations = serviceActions(connector)
        guard operations.contains(self == .view ? "browse" : "find") else { return [] }
        var result = required.sorted()
        if self == .agent {
            if operations.contains("extract") { result.append("drive.read") }
        } else {
            if !operations.isDisjoint(with:["preview","download","export"]) { result.append("drive.read") }
            if operations.contains("export") { result.append("drive.export") }
            if operations.contains("upload") { result.append("drive.write") }
        }
        let available = Set(profile.strings("scopes"))
        return result.filter(available.contains)
    }

    private func serviceActions(_ connector: ComponentJSON) -> Set<String> {
        let caller = self == .view ? "view" : "agent"
        return Set(connector.items("operations").compactMap { op in
            guard op["availability"] == .array([.string(caller)]), op.text("connection") == rawValue,
                  let exec = op["execution"], exec.text("adapter") == "host", exec["version"] == .number(1),
                  exec.text("capability") == "service", exec["profile"]?.fieldID == rawValue else { return nil }
            switch (self,exec.text("action"),op.fieldID) {
            case (.view,"read","browse"), (.view,"read","details"), (.view,"read","preview"),
                 (.view,"create","download"), (.view,"create","export"), (.view,"create","upload"),
                 (.agent,"read","find"), (.agent,"read","details"), (.agent,"read","extract"):
                return op.fieldID
            default: return nil
            }
        })
    }

    func verifies(_ response: ComponentJSON, profile: ComponentJSON, query: [URLQueryItem]) -> Bool {
        let names = query.map(\.name)
        let required: Set<String> = ["scope","include_granted_scopes","access_type","prompt","code_challenge_method",
                                     "code_challenge","state","response_type","client_id","redirect_uri"]
        guard Set(names) == required, names.count == required.count, response.text("drivePurpose") == rawValue,
              response["externalScopes"] == .array(Self.providerScopes.map(ComponentJSON.string)) else { return false }
        let values = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
        guard let client = values["client_id"],
              client.wholeMatch(of:/[1-9][0-9]*-[a-z0-9]+\.apps\.googleusercontent\.com/) != nil,
              response["pickerClientID"] == nil || response["pickerClientID"] == .string(client),
              profile["pickerClientID"] == nil || profile["pickerClientID"] == .string(client)
        else { return false }
        return values["response_type"] == "code" && values["scope"] == Self.providerScopes.joined(separator:" ") &&
            values["include_granted_scopes"] == "false" && values["access_type"] == "offline" &&
            values["prompt"] == "select_account consent" && values["code_challenge_method"] == "S256"
    }

    static func matchesAgent(_ account: ComponentJSON, installation: String) -> Bool {
        account.text("installation") == installation && account.text("entry") == agent.rawValue &&
            account.text("declaration") == agent.rawValue && account.text("method") == "oauth" &&
            account.text("origin") == agent.origin && account.items("scopes").count == Set(account.strings("scopes")).count &&
            agent.permits(Set(account.strings("scopes")))
    }

    static func agentActions(_ connector: ComponentJSON?, _ account: ComponentJSON?, installation: String) -> Set<String> {
        guard let account, let connector, matchesAgent(account,installation:installation) else { return [] }
        let actions = agent.serviceActions(connector)
        guard actions.contains("find") else { return [] }
        return account.strings("scopes").contains("drive.read") ? actions : actions.subtracting(["extract"])
    }
}

struct GoogleDriveConsent: View {
    let purpose: GoogleDrivePurpose
    let offered: [String]
    @Binding var draft: ComponentAccountDraft

    var body: some View {
        Text(verbatim:purpose.title).desktopUIFont(.headline)
        Text(purpose == .agent
             ? L10n.text("This separate, read-only connection uses Google Drive MCP. Choose it in each private task to search files with a local model.")
             : L10n.text("Browse authorized files in the app. Agent access requires a separate connection."))
            .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
        Text(L10n.text("Google grants openid and drive.file for your identity and files shared with this app. Google may allow edits. Aides only enables the actions you approve."))
            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
        ForEach(purpose.options.filter(offered.contains),id:\.self) { scope in
            Toggle(purpose.permissionLabel(scope),isOn:Binding(get:{ draft.scopes.contains(scope) },set:{ enabled in
                var selected = Set(draft.scopes)
                if enabled { selected.insert(scope) } else {
                    selected.remove(scope)
                    if scope == "drive.read" { selected.remove("drive.export") }
                }
                draft.scopeText = selected.sorted().joined(separator:", ")
            })).toggleStyle(.switch).accessibilityIdentifier(scope)
                .disabled(scope == "drive.export" && !draft.scopes.contains("drive.read"))
        }
    }
}
