import AidesCore
import Foundation

extension CloudflareAPI {
    static let inventoryRoutes: [ServiceRoute] = [
        CloudflareService.route("workers", ["account.read","workers.read"]),
        CloudflareService.route("versions", ["account.read","workers.read"], inputs:["cursor"]),
        CloudflareService.route("deployments", ["account.read","workers.read"]),
        CloudflareService.route("pages", ["account.read","pages.read"], inputs:["cursor"]),
        CloudflareService.route("pagedeployments", ["account.read","pages.read"], inputs:["cursor"]),
        CloudflareService.route("buckets", ["account.read","r2.read"], inputs:["cursor"]),
        CloudflareService.route("settings", ["zone.read","settings.read"]),
        CloudflareService.route("certificates", ["zone.read","ssl.read"], widget:true)
    ]

    func verifyAccount() async throws {
        let body = try await rest(accounts)
        guard body["result"]?["id"] == .string(account) else { throw ComponentAdapterError.denied }
    }

    func selected(_ type: String) throws -> String {
        guard parts.count == 3, parts[1] == type,
              parts[2].wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil else { throw ComponentAdapterError.denied }
        return parts[2]
    }

    func inventory() async throws -> CJ {
        if ["workers","pages","buckets"].contains(operation), resource != account { throw ComponentAdapterError.denied }
        try await verifyAccount()
        let scripts = accounts + ["workers", "scripts"]
        let projects = accounts + ["pages", "projects"]
        switch operation {
        case "workers":
            let body = try await rest(scripts)
            guard let scripts = body["result"]?.arrayValue else { throw ComponentAdapterError.invalid }
            return result(try scripts.prefix(200).map {
                let name = try $0.field("id")
                return row(name, $0["modified_on"]?.text ?? "", ["name":.string(name)])
            }, status:scripts.count > 200 ? "partial" : nil)
        case "versions":
            return try await page(scripts + [selected("worker"),"versions"], key:"items") {
                row(try $0.field("id"), $0["metadata"]?["created_on"]?.text ?? "")
            }
        case "deployments":
            let body = try await rest(scripts + [selected("worker"),"deployments"])
            guard let entries = body["result"]?["deployments"]?.arrayValue, entries.count <= 200
            else { throw ComponentAdapterError.invalid }
            return result(try entries.map { entry in
                let versions = entry["versions"]?.list.compactMap { $0["version_id"]?.stringValue } ?? []
                return row(try entry.field("id"), ServiceRowText.details([entry["created_on"]?.text ?? ""] + versions))
            })
        case "pages":
            return try await page(projects) {
                let name = try $0.field("name")
                return row(name, $0["created_on"]?.text ?? "", ["name":.string(name)])
            }
        case "pagedeployments":
            let name = try selected("pages")
            return try await page(projects + [name,"deployments"]) {
                guard $0["project_name"] == nil || $0["project_name"] == .string(name) else { throw ComponentAdapterError.denied }
                let details = [$0["latest_stage"]?["status"]?.text, $0["created_on"]?.text]
                return row(try $0.field("id"), ServiceRowText.details(details.compactMap { $0 }))
            }
        case "buckets":
            var query = [URLQueryItem(name:"per_page",value:"20")]
            func valid(_ key: CJ) -> Bool {
                key.text.wholeMatch(of: /[a-zA-Z0-9_.+=\/-]{1,2048}/) != nil
            }
            if let key = input["cursor"] {
                guard valid(key) else { throw ComponentAdapterError.invalid }
                query.append(.init(name:"cursor",value:key.text))
            }
            let body = try await rest(accounts + ["r2","buckets"], query)
            guard let buckets = body["result"]?["buckets"]?.arrayValue, buckets.count <= 20
            else { throw ComponentAdapterError.invalid }
            var fields: [String:CJ] = [:]
            if let next = body["result_info"]?["cursor"], next != .null, next != .string("") {
                guard valid(next), next != input["cursor"], !buckets.isEmpty else { throw ComponentAdapterError.invalid }
                fields["next"] = next
            }
            return result(try buckets.map {
                let name = try $0.field("name")
                return row(name, $0["location"]?.text ?? "", ["name":.string(name)])
            }, fields:fields)
        default: throw ComponentAdapterError.denied
        }
    }

    func settings() async throws -> CJ {
        var rows: [CJ] = []
        var issue: CloudflareIssue?
        for key in ["cache_level","browser_cache_ttl","ssl","min_tls_version","security_level","always_use_https"] {
            do {
                let body = try await rest(zones + ["settings",key])
                guard body["result"]?["id"] == .string(key), let value = body["result"]?["value"],
                      let label = value.stringValue ?? value.intValue.map(String.init)
                else { throw ComponentAdapterError.invalid }
                rows.append(row(key,label))
            } catch let failure as CloudflareIssue {
                issue = failure
                if failure.status == "rateLimited" { break }
                rows.append(row(key,failure.status))
            }
        }
        var fields: [String:CJ] = [:]
        if let retry = issue?.retry { fields["retryAfter"] = .int(retry) }
        return result(rows, status:issue.map { $0.status == "rateLimited" ? $0.status : "partial" }, fields:fields)
    }

    func certificates() async throws -> CJ {
        let body = try await rest(zones + ["ssl","certificate_packs"], [.init(name:"status",value:"all")])
        guard let packs = body["result"]?.arrayValue, packs.count <= 200 else { throw ComponentAdapterError.invalid }
        return result(try packs.map {
            let id = try $0.field("id"), status = try $0.field("status")
            return row($0["type"]?.stringValue ?? id,status,["id":.string(id),"status":.string(status)])
        })
    }
}
