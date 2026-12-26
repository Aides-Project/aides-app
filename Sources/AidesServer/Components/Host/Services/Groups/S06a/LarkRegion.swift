import AidesCore
import Foundation

/// The two apps share wire formats, never identities or an endpoint fallback.
enum LarkRegion: String, Sendable {
    case feishu, lark

    var domain: String { self == .feishu ? "feishu.cn" : "larksuite.com" }
    var origin: String { "https://open." + domain }

    func routes() -> [ServiceRoute] {
        func route(_ operation: String, _ fields: Set<String>, _ scopes: Set<String>) -> ServiceRoute {
            ServiceRoute(profile:rawValue, operation:operation, action:operation == "append" ? "update" : "read",
                         origin:origin, endpoint:.official(origin), methods:["oauth"],
                         scopes:scopes.union(["folder.read"]), callers:["view"],
                         inputs:fields.union(["resource"]), uses:[.display])
        }
        return [
            route("search", ["query","page"], []),
            route("blocks", ["file","page","block"], ["docs.read"]),
            route("append", ["file","document","revision","version","text"], ["docs.read","docs.write"])
        ]
    }
}

struct LarkFile: Sendable, Equatable {
    let id: String
    let title: String
    let type: String
    let link: String

    init(_ row: CJ, region: LarkRegion, folder: String) throws {
        guard let id = row["token"]?.stringValue, LarkAPI.valid(id),
              let type = row["type"]?.stringValue, ["docx","bitable"].contains(type),
              let title = row["name"]?.stringValue, title.utf8.count <= 1024,
              row["parent_token"] == .string(folder), row["shortcut_info"] == nil,
              let link = row["url"]?.stringValue, link.utf8.count <= 1024,
              let url = URLComponents(string:link,encodingInvalidCharacters:false),
              let host = url.host, host == region.domain || (
                host.hasSuffix("." + region.domain) &&
                host.dropLast(region.domain.count + 1).wholeMatch(of:/[a-z0-9][a-z0-9-]{0,62}/) != nil
              ),
              link == "https://" + host + (type == "docx" ? "/docx/" : "/base/") + id
        else { throw ComponentAdapterError.denied }
        self.id = id
        self.title = title
        self.type = type
        self.link = link
    }

    var item: CJ {
        .object(["id":.string(id),"title":.string(title),"type":.string(type),"link":.string(link)])
    }
}

/// Names are needed only for the provider's wire format. Writes must resolve
/// the stable ID again and compare the approved name, type and options.
struct LarkColumn: Sendable, Equatable {
    let id: String
    let name: String
    let type: Int
    let multiple: Bool
    let options: [String:String]

    init(_ field: CJ) throws {
        guard let id = field["field_id"]?.stringValue, LarkAPI.valid(id),
              let name = field["field_name"]?.stringValue, !name.isEmpty, name.utf8.count <= 1024,
              let type = field["type"]?.intValue, type > 0,
              field["property"]?["multiple"] == nil || field["property"]?["multiple"]?.boolValue != nil
        else { throw ComponentAdapterError.invalid }
        self.id = id
        self.name = name
        self.type = type
        multiple = field["property"]?["multiple"]?.boolValue == true
        var map = [String:String]()
        if [3,4].contains(type), let raw = field["property"]?["options"], raw != .null {
            guard let list = raw.arrayValue, list.count <= 1024 else { throw ComponentAdapterError.invalid }
            var names = Set<String>()
            for option in list {
                guard let key = option["id"]?.stringValue, LarkAPI.valid(key), map[key] == nil,
                      let title = option["name"]?.stringValue, !title.isEmpty, title.utf8.count <= 1024,
                      names.insert(title).inserted else { throw ComponentAdapterError.invalid }
                map[key] = title
            }
        }
        options = map
    }
}
