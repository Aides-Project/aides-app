import Foundation
import AidesCore

/// Only the legacy package decoder supplies implicit resource and page fields.
struct BoundService {
    let fields: [String]
    let pagination: Set<String>
    init(_ e:CJ, legacy:Bool) {
        fields = e["resourceFields"]?.strings ?? (legacy ? ["owner","repo"] : [])
        pagination = Set(e["pagination"]?.strings ?? (legacy ? ["page","per_page"] : []))
    }

    static func resolve(_ execution:CJ, selector:String?, config:CJ, legacy:Bool) throws -> CJ {
        var resource = execution["fixed"]?.objectValue ?? [:]
        if let url = execution["url"]?.text, let domain = URL(string:url)?.host {
            resource["origin"] = .string("https://"+domain)
        }
        for key in execution["bind"]?.strings ?? [] {
            guard let value = config[key] else { throw ComponentAdapterError.denied }
            resource[key] = value
        }
        if let selector { try BoundService(execution,legacy:legacy).bind(selector,to:&resource,legacy:legacy) }
        return .object(resource)
    }

    func bind(_ selector:String, to resource:inout [String:CJ], legacy:Bool) throws {
        resource["resource"] = .string(selector)
        if fields.isEmpty { return }
        let values = selector.components(separatedBy:"/")
        if legacy && values.count != fields.count { return }
        guard values.count == fields.count, values.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ComponentAdapterError.denied
        }
        for (key,value) in zip(fields,values) { resource[key] = .string(value) }
    }

    func permits(_ input:CJ, from parent:CJ) -> Bool {
        input.objectValue?.allSatisfy { key,value in
            parent[key] == value || (pagination.contains(key) && (1...100).contains(value.intValue ?? 0))
        } == true
    }

    static func project(_ result:CJ, map:[String:CJ], status:CJ) throws -> CJ {
        var fields = ["status":status]
        for (name,path) in map {
            var item = result
            for key in path.text.components(separatedBy:".") {
                if let index = Int(key), let list = item.arrayValue, list.indices.contains(index) { item = list[index] }
                else if let child = item[key] { item = child }
                else { throw ComponentAdapterError.failed }
            }
            fields[name] = item
        }
        return .object(fields)
    }
}

/// A validator belongs to one exact authorized rule and never enters a script.
actor ConditionalRead {
    nonisolated let previous:CJ?
    nonisolated let tag:String?
    private(set) var received:String?
    init(_ value:CJ?, tag:String?) {
        previous = value
        self.tag = value == nil ? nil : tag
    }
    func save(_ tag:String?) {
        guard let tag, tag.utf8.count <= 256, tag.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }),
              tag.hasPrefix("\"") || tag.hasPrefix("W/\""), tag.hasSuffix("\"") else { return }
        received = tag
    }
}
