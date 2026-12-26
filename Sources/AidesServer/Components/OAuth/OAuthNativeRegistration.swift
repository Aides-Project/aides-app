import AidesCore
import Foundation

extension OAuthServiceProfile {
    /// These services return code and state on a provider-specific redirect.
    /// Reject an unexpected issuer as well as mismatched state. The issuer
    /// itself remains pinned in the signed identity and registration digest.
    var callbackIssuer: String? {
        native && ["linear","dropbox","todoist","airtable","zoom","trakt"].contains(id) ? nil : issuer
    }

    var fixedCallbackPort: Int? {
        native && id == "airtable" ? AirtableOAuth.callbackPort : nil
    }

    /// Narrow exceptions for signed native clients. The signature alone cannot
    /// point a dedicated identity RPC at a different token issuer, or pair a
    /// local permission with a more powerful remote scope.
    func validateNativeRegistration() throws {
        guard native else { return }
        let allowed: [String:String]
        let denied = ComponentAdapterError.denied
        switch id {
        case "trakt":
            guard TraktAppLink.isEnabled, clientID == TraktAppLink.clientID,
                  component == "movies", callbackType == "appLink", callbackPath == TraktAppLink.path,
                  issuer == "https://auth.trakt.tv", origin == "https://api.trakt.tv",
                  authorizationURL == issuer + "/oauth/authorize", tokenURL == issuer + "/oauth/token",
                  revocationURL == issuer + "/oauth/revoke", apiRoot == "/users",
                  identityPath == "/users/settings", identityField == "uuid", refreshPolicy == .rotate,
                  actions.allSatisfy({ action in
                      action.uses == ["display"] ||
                      (action.operation == "shortlist" && action.action == "read" &&
                       action.callers == ["view","agent"] && action.uses == ["display","localModel"])
                  }) else { throw denied }
            allowed = ["public":"public"]
        case "airtable":
            guard component == id, issuer == "https://airtable.com", origin == "https://api.airtable.com",
                  authorizationURL == issuer + "/oauth2/v1/authorize", tokenURL == issuer + "/oauth2/v1/token",
                  revocationURL == nil, apiRoot == "/v0", identityPath == "/v0/meta/whoami",
                  identityField == "id", refreshPolicy == .rotate,
                  actions.allSatisfy({ $0.scopes.contains("schema") }) else { throw denied }
            allowed = ["schema":"schema.bases:read","read":"data.records:read","write":"data.records:write"]
        case "zoom":
            guard component == id, issuer == "https://zoom.us", origin == "https://api.zoom.us",
                  authorizationURL == issuer + "/oauth/authorize", tokenURL == issuer + "/oauth/token",
                  revocationURL == issuer + "/oauth/revoke", apiRoot == "/v2",
                  identityPath == "/v2/users/me", identityField == "id", refreshPolicy == .rotate,
                  actions.allSatisfy({ $0.scopes.contains("identity") && $0.uses == ["display"] }) else { throw denied }
            allowed = ["identity":"user:read:user","list":"meeting:read:list_meetings",
                       "read":"meeting:read:meeting","create":"meeting:write:meeting",
                       "update":"meeting:update:meeting","cancel":"meeting:delete:meeting",
                       "summary":"meeting:read:summary","recordings":"cloud_recording:read:list_recording_files",
                       "transcript":"cloud_recording:read:meeting_transcript"]
        case "linear":
            guard component == id, issuer == "https://linear.app", origin == "https://api.linear.app",
                  authorizationURL == issuer + "/oauth/authorize", tokenURL == origin + "/oauth/token",
                  revocationURL == origin + "/oauth/revoke", apiRoot == "/graphql",
                  identityPath == apiRoot, identityField == "id", refreshPolicy == .rotate
            else { throw denied }
            allowed = ["read":"read","issues":"issues:create","comments":"comments:create"]
        case "dropbox":
            guard component == id, issuer == "https://www.dropbox.com", origin == "https://api.dropboxapi.com",
                  authorizationURL == issuer + "/oauth2/authorize", tokenURL == origin + "/oauth2/token",
                  revocationURL == origin + "/2/auth/token/revoke", apiRoot == "/2",
                  identityPath == "/2/users/get_current_account", identityField == "account_id",
                  refreshPolicy == .retainIfOmitted else { throw denied }
            let names = ["account_info.read","files.metadata.read","files.content.read","files.content.write"]
            allowed = Dictionary(uniqueKeysWithValues:names.map { ($0,$0) })
        case "todoist":
            guard component == id, issuer == "https://app.todoist.com", origin == "https://api.todoist.com",
                  authorizationURL == issuer + "/oauth/authorize", tokenURL == origin + "/oauth/access_token",
                  revocationURL == origin + "/api/v1/revoke", apiRoot == "/api/v1",
                  identityPath == "/api/v1/user", identityField == "id", refreshPolicy == .rotate
            else { throw denied }
            allowed = ["read":"data:read","add":"task:add","write":"data:read_write"]
        default:
            // Standard GET identity and issuer-bearing callbacks only.
            return
        }
        guard scopes.allSatisfy({ allowed[$0.key] == $0.value }) else { throw denied }
    }
}
