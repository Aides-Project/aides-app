import AidesCore
import Foundation
import SwiftUI

/// The workspace host advertises reviewed API permissions for this installation.
/// These limits are independent of the two identity scopes in the browser.
enum VercelAccess {
    static let entry = ComponentOAuthService.vercel.rawValue
    static let origin = ComponentOAuthService.vercel.origin
    static let required = "project.read"
    static let options = ["domains.read", "deployments.read", "events.read"]

    static func valid(_ scopes: [String]) -> Bool {
        let mask = Set(scopes)
        return scopes.count == mask.count && mask.contains(required) &&
            mask.isSubset(of:options + [required]) &&
            (!mask.contains("events.read") || mask.contains("deployments.read"))
    }

    static func profile(_ access: ComponentAccountAccess?, item: ComponentJSON) -> ComponentJSON? {
        let connector = item["connectors"]?[entry]
        let choices = ComponentAccountDraft.declarations(connector)
        guard item.isOfficial, item["manifest"]?.fieldID == entry, choices.count == 1,
              !ComponentAccountAccess.requiresStandardProfile(connector),
              let access, access.pairedCallbacks, access.availability == "available",
              let profile = access.profile(entry:entry,choice:choices.first,standard:false),
              validProfile(profile) else { return nil }
        return profile
    }

    private static func validProfile(_ profile: ComponentJSON) -> Bool {
        profile.fieldID == entry && profile.text("declaration") == entry && profile.text("origin") == origin &&
            profile.text("authorizationURL") == "https://vercel.com/oauth/authorize" &&
            profile.text("callbackPath") == "/oauth/vercel" && profile["issuer"] == nil &&
            !profile.flag("standard") && !profile.flag("deviceFlow") && profile.flag("verifiesIdentity") &&
            profile.items("scopes").count == profile.strings("scopes").count && valid(profile.strings("scopes"))
    }

    static func verifies(_ profile: ComponentJSON, query: [URLQueryItem]) -> Bool {
        let keys: Set<String> = ["client_id", "response_type", "redirect_uri", "scope", "state",
                                 "code_challenge_method", "code_challenge", "prompt"]
        guard validProfile(profile), query.count == keys.count, Set(query.map(\.name)) == keys else { return false }
        let values = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
        // OAuthLoopbackReceiver also pins the state and exact callback to this Mac.
        return values["client_id"]?.wholeMatch(of:/cl_[a-zA-Z0-9]{32}/) != nil &&
            values["scope"] == "offline_access openid" && values["response_type"] == "code" &&
            values["prompt"] == "consent" && values["code_challenge_method"] == "S256" &&
            values["code_challenge"]?.wholeMatch(of:/[A-Za-z0-9_-]{43}/) != nil
    }

    static func reads(_ connector: ComponentJSON?) -> Set<String> {
        Set((connector?.items("operations") ?? []).compactMap { operation -> String? in
            guard let execution = operation["execution"], execution.text("adapter") == "host",
                  execution.text("capability") == "service", execution.text("action") == "read",
                  execution["profile"]?.fieldID == entry, operation.text("connection") == entry,
                  operation.strings("availability").contains("view") else { return nil }
            return operation.fieldID
        })
    }

    static func offered(_ profile: ComponentJSON?, connector: ComponentJSON?) -> [String] {
        let reads = reads(connector)
        let scopes = (profile?.strings("scopes") ?? []).filter { reads.contains(String($0.dropLast(".read".count))) }
        return valid(scopes) ? scopes : []
    }

    static func unavailable(_ availability: String?) -> String {
        switch availability {
        case "missingReview", nil:
            L10n.text("Vercel access is off. The workspace host has no approved Vercel API configuration. Signing in alone cannot grant project access.")
        default: ComponentAccountAccess.Failure.unavailable(standard:false,status:availability)
        }
    }

    static func label(_ scope: String) -> String {
        switch scope {
        case required: L10n.text("Verify team membership and read the selected project")
        case "domains.read": L10n.text("Check one domain’s verification status")
        case "deployments.read": L10n.text("Read deployments for this project")
        case "events.read": L10n.text("Read events for a selected deployment")
        case "refresh.read": L10n.text("Background refresh (unavailable)")
        default: scope
        }
    }

    static var purpose: String {
        L10n.text("Read-only access in the Vercel page. Agents, widgets and automations cannot use this connection.")
    }
}

struct VercelConsent: View {
    let scopes: [String]
    @Binding var draft: ComponentAccountDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopEditableField(L10n.text("Account name"), text: $draft.name)
            Text(L10n.text("Sign in at vercel.com. Vercel verifies your identity and lets the workspace host renew access. Choose a team and project separately in your Area."))
                .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
            Text(VercelAccess.purpose).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal:false,vertical:true)
        }
        Label(VercelAccess.label(VercelAccess.required),systemImage:"checkmark")
            .desktopUIFont(.callout)
        ForEach(VercelAccess.options.filter(scopes.contains),id:\.self) { scope in
            Toggle(VercelAccess.label(scope),isOn:Binding(get:{ draft.scopes.contains(scope) },set:{ enabled in
                var selected = Set(draft.scopes)
                if enabled { selected.insert(scope) }
                else {
                    selected.remove(scope)
                    if scope == "deployments.read" { selected.remove("events.read") }
                }
                draft.scopeText = selected.sorted().joined(separator:", ")
            })).toggleStyle(.switch).accessibilityIdentifier("vercel." + scope)
                .disabled(scope == "events.read" && !draft.scopes.contains("deployments.read"))
            if scope == "events.read", !draft.scopes.contains("deployments.read") {
                Text(ccText("Allow deployment reads first to select events.", "先允许读取部署，才能选择读取部署事件。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
    }
}
