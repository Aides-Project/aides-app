import AidesCore
import Foundation

extension ActivationSource {
    static func requiresChoice(_ operation: CJ) -> Bool {
        guard let execution = operation["execution"] else { return true }
        if operation["connection"] != nil || operation["resources"]?.list.isEmpty == false { return true }
        switch execution["adapter"]?.text {
        case "storage", "javascript", "http": return false
        case "host": return !["model", "content"].contains(execution["capability"]?.text ?? "")
        default: return true
        }
    }

    /// Permission for one operation on this particular source, not a
    /// connector-wide union of provider, caller or local file permissions.
    func missing(_ operation: CJ, definition: CJ, in state: ServerState) -> String? {
        guard let execution = operation["execution"], let adapter = execution["adapter"]?.stringValue,
              let name = operation["id"]?.stringValue else { return "unavailable" }
        let capability = execution["capability"]?.text
        let profile = execution["profile"]?["id"]?.text
        let resources = AppleSourceGrant.ordinaryResources(settings)
        if adapter == "host", operation["availability"]?.strings.contains(where:{
            HostContract.permits(operation,$0)
        }) != true { return "unavailable" }

        if AppleHost.matches(execution) {
            if let ticket {
                return ticket.invocation.profile == profile && ticket.invocation.input["actions"]?.strings.contains(name) == true
                    ? nil : "authorization"
            }
            guard let caller = operation["availability"]?.strings.first,
                  (try? AppleHost.selection(operation,caller:caller,binding:binding,settings:settings,state:state)) != nil
            else { return "device" }
            return nil
        }
        if SystemSamplingHost.matches(execution) {
            guard let selection = try? SystemSamplingHost.selection(settings,state:state),
                  !selection.cloud || binding.eligible else { return "device" }
            return nil
        }
        if adapter == "cli" || adapter == "files" || capability == "command" ||
            (adapter == "mcp" && execution["program"] != nil) {
            guard directory, let host = state.devices?.host,
                  (try? ResourceChoice.host(host,in:state)) != nil else { return "directory" }
            if operation["resources"]?.list.isEmpty == false && resources.isEmpty { return "resource" }
            return nil
        }
        if capability == "service" || capability == "sync", let profile, !profile.hasPrefix("oauth."),
           !ServiceHost.adapters.contains(where: { adapter in
               adapter.routes.contains { $0.profile == profile && $0.operation == name }
           }) { return "unavailable" }

        let needsAccount = operation["connection"] != nil ||
            (capability == "file" && definition["connections"]?.list.isEmpty == false)
        if needsAccount || settings["connection"] != nil {
            guard let id = settings["connection"]?.uuid, let row = state.components.connections[id],
                  row["entry"] == .string(binding.entry), row["installation"] == .string(binding.component),
                  (try? state.checkConnection(row,id:id,operation:operation,definition:definition)) != nil
            else { return "account" }
            if let url = execution["url"]?.stringValue, let origin = row["origin"]?.stringValue,
               !url.hasPrefix(origin + "/") { return "authorization" }
            if row["origin"] == .string(GitHubAppOAuth.origin), row["generation"] != nil {
                guard let account = try? HostAccount.decode(row),
                      let repo = try? GitHubAppRepository.selection(settings,for:account),
                      repo.permits([name],for:account) else { return "authorization" }
            }
            if row["declaration"] == .string("gmail"), !GmailService.allows(operation,account:row,automatic:false) {
                return "authorization"
            }
        }
        if capability == "service" || capability == "sync" {
            guard let profile else { return "unavailable" }
            if let reason = serviceIssue(profile,name:name,operation:operation,resources:resources,in:state) {
                return reason
            }
        }
        if adapter == "storage" { return nil }
        let required = operation["resources"]?.strings ?? []
        if !required.isEmpty && resources.isEmpty {
            return ["file","format","system","model"].contains(capability ?? "") ? "file" : "resource"
        }
        if !required.isEmpty, definition["resources"]?.list.contains(where:{
            $0["type"] == .string("repository") && required.contains($0["id"]?.text ?? "")
        }) == true {
            guard !resources.isEmpty, resources.allSatisfy({ (try? GitHubOperation.repository($0)) != nil })
            else { return "resource" }
        }
        if capability == "file" || capability == "format" || capability == "system" ||
            (capability == "model" && !required.isEmpty) || required.contains("attachments") {
            guard let host = state.devices?.host, (try? ResourceChoice.host(host,in:state)) != nil else { return "device" }
            return fileAccess(operation,resources:resources) ? nil : "file"
        }
        return nil
    }

    private func fileAccess(_ operation: CJ, resources: [String]) -> Bool {
        let source = files["source"].flatMap { resources.contains($0.resource) ? $0 : nil }
        let output = files["output"].flatMap { resources.contains($0.resource) ? $0 : nil }
        let read = source?.actions.contains("read") == true
        let create = output?.actions.contains("create") == true
        if ComponentCellMetric.supports(operation) {
            return source?.metric?.isValid == true && source?.actions == ["metric"]
        }
        let execution = operation["execution"]
        if execution?["capability"] == .string("format") {
            return read || (execution?["action"] == .string("transform") && create)
        }
        if execution?["capability"] != .string("file") { return read }
        switch execution?["action"]?.text {
        case "list": return source?.actions.contains("list") == true || source?.pin.name != nil || create
        case "create": return create
        case "update", "delete": return source?.actions.contains(execution?["action"]?.text ?? "") == true
        case "move": return source?.actions.contains("move") == true && create
        case "read" where execution?["profile"]?["id"] == .string("receipt"): return create || read
        default: return read
        }
    }

    private func serviceIssue(_ profile: String, name: String, operation: CJ, resources: [String],
                              in state: ServerState) -> String? {
        let row = settings["connection"]?.uuid.flatMap { state.components.connections[$0] }
        if profile.hasPrefix("oauth.") {
            guard let row, let account = try? HostAccount.decode(row),
                  let provider = try? OAuthServiceRead.provider(for:account,binding:binding,operation:operation,in:state),
                  let service = provider.standard, resources == [service.id] else { return "authorization" }
            return nil
        }
        let routes = ServiceHost.adapters.flatMap { $0.routes }.filter { $0.profile == profile && $0.operation == name }
        guard routes.count == 1, let route = routes.first, operation["execution"]?["action"] == .string(route.action),
              !route.callers.isDisjoint(with:operation["availability"]?.strings ?? []) else { return "unavailable" }
        if route.requiresResource && resources.isEmpty { return "resource" }
        if case .anonymous = route.endpoint {
            guard profile == "rss", row == nil, !resources.isEmpty,
                  resources.allSatisfy({ (try? RSSSource($0)) != nil }) else { return "resource" }
            return nil
        }
        guard let row, let account = try? HostAccount.decode(row), account.origin == route.origin,
              !account.expired, route.methods.contains(account.method), !route.scopes.isEmpty,
              route.scopes.isSubset(of:account.scopes) else { return "authorization" }
        switch profile {
        case "cloudflare":
            guard resources.count == 1, let parts = resources.first?.components(separatedBy:"/"),
                  parts.first == account.subject, CloudflareService.validID(account.subject)
            else { return "resource" }
            switch parts.count {
            case 1:
                guard ["zones","workers","pages","buckets"].contains(name) else { return "resource" }
            case 2 where CloudflareService.validID(parts[1]):
                guard ["zone","settings","certificates","dns","dnscreate","dnsupdate","dnsdelete",
                       "purge","traffic","security","refresh"].contains(name),
                      account.scopes.contains("zone.read") else { return "resource" }
            case 3 where parts[2].wholeMatch(of:/[A-Za-z0-9_-]{1,128}/) != nil:
                let valid = ["worker":["versions","deployments","workerstats","refresh"],
                             "pages":["pagedeployments"],"r2":["usage"]]
                guard valid[parts[1]]?.contains(name) == true,
                      account.scopes.contains("account.read") else { return "resource" }
            default: return "resource"
            }
        case "notion":
            let page = ["page","blocks","createpage","append","editblock"].contains(name)
            guard resources.allSatisfy({ raw in
                let parts = raw.components(separatedBy:"/")
                return parts.first == account.subject && parts.count == (page ? 3 : 4) &&
                    parts[1] == (page ? "page" : "source") && parts.dropFirst(2).allSatisfy(NotionAPI.valid)
            }) else { return "resource" }
        case "onedrive":
            guard resources.allSatisfy({ raw in
                let parts = raw.components(separatedBy:"/")
                return parts.count == 2 && parts.allSatisfy(OneDrive.validID) && parts[1].lowercased() != "root"
            }) else { return "resource" }
        case "webdav": if resources != ["dav"] { return "resource" }
        default: break
        }
        return nil
    }
}
