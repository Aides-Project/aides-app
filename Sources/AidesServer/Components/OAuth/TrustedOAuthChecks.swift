import Foundation

extension TrustedOAuth.Registration {
    fileprivate typealias Check = TrustedOAuth.Check

    var googleProject: Substring? {
        guard clientID.hasSuffix(".apps.googleusercontent.com") else { return nil }
        return clientID.prefix { $0 != "-" }
    }

    func valid(now: Date) -> Bool {
        #if DEBUG && !AIDES_RELEASE_BUILD
        guard TrustedOAuth.TestClient.allows(self) else { return false }
        #endif
        let service = review.service
        // A public review record is indexed by service, environment and a
        // non-secret numeric reference. No URLs, free text or credential blobs.
        let prefix = service.rawValue + "." + environment.rawValue + "."
        guard review.reference.hasPrefix(prefix),
              review.reference.dropFirst(prefix.count).wholeMatch(of:/[1-9][0-9]{0,11}/) != nil,
              (github != nil) == (service == .github),
              (agent != nil) == (service == .gmailagent || service == .googledriveagent),
              !pickerEnabled || service == .googledrive || service == .googledriveagent,
              remoteScopes.isEmpty || service == .cloudflare || service == .vercel
        else { return false }
        var needed: Set<Check> = [.publicClient, .identity, .refresh, .revocation, .distribution]
        if service == .github {
            needed.formUnion([.deviceFlow,.installationSelection])
        } else {
            needed.insert(.loopbackPKCE)
        }
        switch service {
        case .github:
            guard validGitHub else { return false }
        case .gmail, .gmailagent, .googledrive, .googledriveagent:
            needed.insert(.limitedUse)
            if agent != nil {
                needed.formUnion([.standardTier,.verifiedDeletion,.regionalAccess,.adminAccess,.agentClient,.mcpAPI])
            } else {
                needed.insert(.humanOnly)
            }
            if service == .googledrive || service == .googledriveagent {
                needed.formUnion([.standardTier,.verifiedDeletion,.regionalAccess,.adminAccess,.driveAPI])
                if pickerEnabled { needed.insert(.picker) }
            }
            guard validGoogle(now:now) else { return false }
        case .onedrive, .outlook:
            needed.insert(.delegated)
            guard validMicrosoft else { return false }
        case .cloudflare:
            needed.insert(.scopeMapping)
            guard validCloudflare else { return false }
        case .vercel:
            needed.formUnion([.scopeMapping,.apiPermissions])
            guard validVercel else { return false }
        }
        return review.checks == needed
    }

    private var validGitHub: Bool {
        guard let github, github.appID > 0, scopes == ["offline_access"],
              clientID.wholeMatch(of:/Iv(1\.|23)[a-zA-Z0-9]{16,64}/) != nil,
              github.owner.wholeMatch(of:/[a-zA-Z0-9][a-zA-Z0-9-]{0,38}/) != nil,
              github.slug.wholeMatch(of:/[a-z0-9][a-z0-9-]{0,99}/) != nil,
              github.name.wholeMatch(of:/[A-Za-z0-9][A-Za-z0-9 ._-]{0,99}/) != nil,
              Set(github.permissions.keys) == ["metadata","pull_requests","checks"],
              github.permissions["metadata"] == "read", github.permissions["checks"] == "read"
        else { return false }
        return github.permissions["pull_requests"] == "read" || github.permissions["pull_requests"] == "write"
    }

    private func validGoogle(now: Date) -> Bool {
        guard clientID.wholeMatch(of:/[1-9][0-9]{0,19}-[a-z0-9]{1,128}\.apps\.googleusercontent\.com/) != nil,
              scopes.contains("openid") else { return false }
        let base = "https://www.googleapis.com/auth/"
        let drive = review.service == .googledrive || review.service == .googledriveagent
        if let agent {
            let tools: Set<String> = drive ? ["search_files","get_file_metadata","read_file_content"] :
                ["search_threads","get_message","update_message_labels","trash_message","untrash_message",
                 "create_draft","get_draft","send_message","reply","forward"]
            let age = now.timeIntervalSince(agent.firstObtained)
            guard agent.standardTier, agent.verifiedDeletion, age >= 0, age < 30 * 86400,
                  (1...5000).contains(agent.dailyLimit), Set(agent.pins.keys) == tools,
                  Set(agent.pins.values).count == tools.count,
                  agent.pins.values.allSatisfy({ $0.wholeMatch(of:/[0-9a-f]{64}/) != nil })
            else { return false }
        }
        if drive { return scopes == ["openid",base + "drive.file"] }
        let mail = agent == nil ? ["gmail.readonly","gmail.labels","gmail.compose","gmail.send","gmail.modify"] :
            ["gmail.messages.readonly","gmail.messages.modify","gmail.messages.delete","gmail.drafts","gmail.send","gmail.modify"]
        let allowed = Set((mail + ["userinfo.email"]).map { base + $0 }).union(["openid"])
        return scopes.isSubset(of:allowed) && scopes.contains(base + mail[0])
    }

    private var validMicrosoft: Bool {
        let required: Set<String> = ["openid","offline_access","User.Read"]
        let business: Set<String> = review.service == .outlook
            ? ["Mail.ReadBasic","Mail.Read","Mail.ReadWrite","Mail.Send"] : ["Files.Read","Files.ReadWrite"]
        guard let id = UUID(uuidString:clientID), id.uuidString.lowercased() == clientID,
              clientID != "00000000-0000-0000-0000-000000000000",
              required.isSubset(of:scopes), !scopes.isDisjoint(with:business) else { return false }
        return scopes.isSubset(of:required.union(business))
    }

    private var validCloudflare: Bool {
        let allowed: [String:Set<String>] = [
            "account.read":["account-settings.read"], "zone.read":["zone.read"], "dns.read":["dns.read"]
        ]
        return clientID.wholeMatch(of:/[0-9a-f]{32}/) != nil
            && remoteScopes["account.read"] != nil && remoteScopes["zone.read"] != nil
            && remoteScopes.allSatisfy { allowed[$0.key] == $0.value }
            && scopes == Set(remoteScopes.values.flatMap { $0 }).union(["offline_access"])
    }

    private var validVercel: Bool {
        // API Permissions are product grants, not additional OAuth scopes.
        let allowed: [String:Set<String>] = [
            "project.read":["Team:Read Only","Projects:Read Only"], "domains.read":["Domains:Read Only"],
            "deployments.read":["Deployments:Read Only"], "events.read":["Deployments:Read Only"]
        ]
        return clientID.wholeMatch(of:/cl_[a-zA-Z0-9]{32}/) != nil
            && scopes == ["openid","offline_access"] && remoteScopes["project.read"] != nil
            && (remoteScopes["events.read"] == nil || remoteScopes["deployments.read"] != nil)
            && remoteScopes.allSatisfy { allowed[$0.key] == $0.value }
    }
}
