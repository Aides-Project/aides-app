import AidesCore
import Foundation
import Network

/// A preflight GET is not an atomic condition at Cloudflare. At least prevent
/// two approvals on this host from racing through the same zone preflight.
private actor CloudflareZoneWrites {
    static let shared = CloudflareZoneWrites()
    private var busy = Set<String>()

    func perform(_ api: CloudflareAPI, domain: String) async throws -> CJ {
        guard busy.insert(api.resource).inserted else { throw ComponentAdapterError.conflict }
        defer { busy.remove(api.resource) }
        return try await api.change(domain)
    }
}

extension CloudflareAPI {
    static let dnsRoutes: [ServiceRoute] = {
        let scopes: Set<String> = ["zone.read","dns.read","dns.write"]
        let new: Set<String> = ["type","name","content","ttl","proxied"]
        let old: Set<String> = ["id","version","oldName","oldType","oldContent","oldTTL","oldProxied"]
        return [
            CloudflareService.route("dns", ["zone.read","dns.read"], inputs:["cursor"]),
            CloudflareService.route("dnscreate", scopes, inputs:new, action:"create"),
            CloudflareService.route("dnsupdate", scopes, inputs:old.union(new), action:"update"),
            CloudflareService.route("dnsdelete", scopes, inputs:old, action:"delete"),
            CloudflareService.route("purge", ["zone.read","cache.purge"], inputs:["urls","count"], action:"update")
        ]
    }()

    private struct Record: Equatable {
        let type: String
        let name: String
        let content: String
        let ttl: Int
        let proxied: Bool

        init(_ value: CJ, previous: Bool = false, remote: Bool = false) throws {
            type = try value.field(previous ? "oldType" : "type")
            name = try value.field(previous ? "oldName" : "name")
            content = try value.field(previous ? "oldContent" : "content")
            let flag = value[previous ? "oldProxied" : "proxied"]
            guard let seconds = value[previous ? "oldTTL" : "ttl"]?.intValue,
                  flag?.boolValue != nil || (remote && flag == nil)
            else { throw ComponentAdapterError.invalid }
            ttl = seconds
            proxied = flag?.boolValue ?? false
        }

        var fields: [String:CJ] {
            ["type":.string(type),"name":.string(name),"content":.string(content),
             "ttl":.int(ttl),"proxied":.bool(proxied)]
        }

        func validate(in domain: String) throws {
            guard name.utf8.count <= 253, name == domain || name.hasSuffix("." + domain),
                  name.components(separatedBy:".").allSatisfy({ $0.wholeMatch(of: /[a-z0-9_][a-z0-9_-]{0,62}/) != nil && !$0.hasSuffix("-") }),
                  ttl == 1 || (!proxied && (60...86400).contains(ttl))
            else { throw ComponentAdapterError.denied }
            let valid: Bool
            switch type {
            case "A": valid = IPv4Address(content) != nil
            case "AAAA": valid = !content.contains("%") && IPv6Address(content) != nil
            case "CNAME": valid = CloudflareAPI.hostname(content) && content != name
            case "TXT":
                valid = !proxied && (2...257).contains(content.utf8.count) && content.hasPrefix("\"") &&
                    content.hasSuffix("\"") && content.utf8.dropFirst().dropLast().allSatisfy {
                        (32...126).contains($0) && $0 != 34 && $0 != 92
                    }
            default: valid = false
            }
            guard valid else { throw ComponentAdapterError.invalid }
        }
    }

    private func version(_ value: CJ) throws -> String {
        // Include tags, comments, settings and timestamps in the precondition
        // without disclosing that metadata to agents or to the package.
        guard value["modified_on"]?.stringValue != nil else { throw ComponentAdapterError.invalid }
        return try TaskBasis.fingerprint([.string(resource),value] as [CJ])
    }

    private func record(_ value: CJ, in domain: String, expected: String? = nil) throws -> CJ {
        let id = try value.field("id"), name = try value.field("name")
        guard CloudflareService.validID(id), expected == nil || expected == id,
              value["zone_id"] == nil || value["zone_id"] == .string(zoneID),
              name == domain || name.hasSuffix("." + domain)
        else { throw ComponentAdapterError.denied }
        let type = try value.field("type")
        let disclose = session.request.caller == "view" || ["A","AAAA","CNAME"].contains(type)
        var fields: [String:CJ] = ["type":.string(type),"name":.string(name),"id":.string(id),
                                   "version":.string(try version(value))]
        if let seconds = value["ttl"]?.intValue { fields["ttl"] = .int(seconds) }
        fields["proxied"] = .bool(value["proxied"]?.boolValue ?? false)
        if disclose, let content = value["content"]?.stringValue { fields["content"] = .string(content) }
        return row(name, ServiceRowText.details([type, fields["content"]?.text ?? "—"]), fields)
    }

    private var records: [String] { zones + ["dns_records"] }

    func dns(_ domain: String) async throws -> CJ {
        if operation == "dns" {
            return try await page(records) { try record($0, in:domain) }
        }
        return try await CloudflareZoneWrites.shared.perform(self,domain:domain)
    }

    /// Fail closed on a partial result. Creation never silently joins an
    /// existing RRset, and deletion must be observable by a fresh list query.
    private func matching(_ name: String) async throws -> [CJ] {
        let body = try await rest(records,[.init(name:"name.exact",value:name),.init(name:"per_page",value:"100")])
        guard let list = body["result"]?.arrayValue, list.count < 100,
              body["result_info"]?["total_count"] == .int(list.count),
              list.allSatisfy({ $0["name"] == .string(name) && CloudflareService.validID($0["id"]?.text ?? "") })
        else { throw ComponentAdapterError.conflict }
        return list
    }

    fileprivate func change(_ domain: String) async throws -> CJ {
        let id: String
        let proposed: Record
        if operation == "dnscreate" {
            proposed = try Record(input)
            try proposed.validate(in:domain)
            let existing = try await matching(proposed.name)
            guard !existing.contains(where: { $0["type"] == .string(proposed.type) }) else {
                throw ComponentAdapterError.conflict
            }
            let created = try await rest(records,command:.post(.object(proposed.fields)))
            guard let newID = created["result"]?["id"]?.stringValue, CloudflareService.validID(newID)
            else { throw ComponentAdapterError.unknown }
            id = newID
        } else {
            id = try input.field("id")
            guard CloudflareService.validID(id) else { throw ComponentAdapterError.invalid }
            let old = try Record(input,previous:true)
            try old.validate(in:domain)
            proposed = operation == "dnsdelete" ? old : try Record(input)
            try proposed.validate(in:domain)
            guard old.type == proposed.type, operation == "dnsdelete" || proposed != old
            else { throw ComponentAdapterError.invalid }
            let path = records + [id]
            let current = try await rest(path)["result"] ?? .null
            let previous = try record(current,in:domain,expected:id)
            guard try Record(current,remote:true) == old, input["version"] == previous["version"]
            else { throw ComponentAdapterError.conflict }
            if operation == "dnsdelete" {
                let removed = try await rest(path,command:.delete)
                guard removed["result"]?["id"] == .string(id),
                      try await !matching(old.name).contains(where: { $0["id"] == .string(id) })
                else { throw ComponentAdapterError.unknown }
                return result([previous],status:"verified")
            }
            let changed = try await rest(path,command:.patch(.object(proposed.fields)))
            guard changed["result"]?["id"] == .string(id) else { throw ComponentAdapterError.unknown }
        }
        let actual = try await rest(records + [id])["result"] ?? .null
        let after = try record(actual,in:domain,expected:id)
        guard try Record(actual,remote:true) == proposed else { throw ComponentAdapterError.unknown }
        return result([after],status:"verified")
    }

    func purge(_ domain: String) async throws -> CJ {
        guard let items = input["urls"]?.arrayValue, let count = input["count"]?.intValue,
              (1...10).contains(count), count == items.count,
              Set(items.compactMap(\.stringValue)).count == count else { throw ComponentAdapterError.invalid }
        for item in items {
            let value = item.text
            guard value.utf8.count <= 2048, value.utf8.allSatisfy({ (33...126).contains($0) }),
                  let parts = URLComponents(string:value,encodingInvalidCharacters:false),
                  parts.scheme == "https", let host = parts.host, Self.hostname(host),
                  host == domain || host.hasSuffix("." + domain), value.hasPrefix("https://" + host + "/"),
                  parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
                  let decoded = value.removingPercentEncoding, !decoded.contains("*"), !decoded.contains("\\"),
                  !decoded.contains("%"), decoded.rangeOfCharacter(from:.controlCharacters) == nil,
                  !parts.path.components(separatedBy:"/").contains(where:{ $0 == "." || $0 == ".." })
            else { throw ComponentAdapterError.denied }
        }
        let body = try await rest(zones + ["purge_cache"],command:.post(.object(["files":.array(items)])))
        guard body["result"]?["id"] == .string(zoneID) else { throw ComponentAdapterError.unknown }
        return result(items.map { row($0.text,"accepted") },status:"accepted")
    }
}
