import AidesCore
import Foundation

struct CanvaAPI: Sendable {
    let scope: CanvaScope
    let exchange: @Sendable (CanvaTool,[String:CJ]) async throws -> CJ
    let deliver: @Sendable (String,String) async throws -> CJ

    static func decode(_ envelope: CJ) throws -> CJ {
        guard envelope["isError"] == nil || envelope["isError"] == .bool(false) else { throw ComponentAdapterError.failed }
        if let trusted = envelope["structuredContent"], trusted.objectValue != nil { return trusted }
        guard let items = envelope["content"]?.arrayValue, items.count == 1, items[0]["type"] == .string("text"),
              let text = items[0]["text"]?.stringValue, text.utf8.count <= 512 << 10,
              let object = try? ComponentJSONDocument.decode(Data(text.utf8),path:"canva"), object.objectValue != nil
        else { throw ComponentAdapterError.invalid }
        return object
    }

    static func id(_ value: CJ?) throws -> String {
        guard let id = value?.stringValue, id.wholeMatch(of: /[a-zA-Z0-9_-]{1,200}/) != nil
        else { throw ComponentAdapterError.invalid }
        return id
    }
    static func designID(_ value: CJ?) throws -> String {
        let id = try id(value)
        guard id.first == "D", id.count == 11 else { throw ComponentAdapterError.invalid }
        return id
    }
    static func text(_ value: CJ?, max: Int = 512) throws -> String {
        guard let text = value?.stringValue, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              text.utf8.count <= max, !text.contains("://"), text.unicodeScalars.allSatisfy({
                  $0 == "\n" || (!CharacterSet.controlCharacters.contains($0) && !$0.properties.isBidiControl)
              }) else { throw ComponentAdapterError.invalid }
        return text
    }
    static func link(_ value: CJ?, design: String? = nil) throws -> CJ {
        guard let link = value?.stringValue,
              link.wholeMatch(of: #/https:\/\/www\.canva\.com\/(d\/[a-zA-Z0-9_-]{1,256}|design\/[a-zA-Z0-9_-]{11}\/[a-zA-Z0-9_-]{1,256}\/(view|edit))/#) != nil,
              link.hasPrefix("https://www.canva.com/d/") || design != nil &&
                link.hasPrefix("https://www.canva.com/design/" + (design ?? "") + "/")
        else { throw ComponentAdapterError.invalid }
        return .string(link)
    }

    /// search-designs spans the entire library. Limit discovery to one explicitly
    /// requested folder page and filter titles here. Do not enumerate the account.
    func folder(_ token: String?) async throws -> ([CJ],String?) {
        var args: [String:CJ] = ["folder_id":.string(scope.folder),"item_types":.array([.string("design")]),
                                "sort_by":.string("modified_descending"),"limit":.int(20)]
        args["continuation"] = token.map(CJ.string)
        let raw = try await exchange(.folder,args)
        guard let items = raw["items"]?.arrayValue, items.count <= 20 else { throw ComponentAdapterError.invalid }
        let next = try raw["continuation"].map { try Self.text($0,max:4096) }
        guard next == nil || next != token else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        let rows = try items.map { item -> CJ in
            guard item["type"] == .string("design"), let design = item["design"] else { throw ComponentAdapterError.invalid }
            let id = try Self.designID(design["id"])
            guard seen.insert(id).inserted else { throw ComponentAdapterError.invalid }
            return .object(["id":.string(id),"title":.string(try Self.text(design["title"]))])
        }
        return (rows,next)
    }

    func requireMember(_ id: String, token: String?) async throws {
        let (rows,_) = try await folder(token)
        guard rows.contains(where:{ $0["id"] == .string(id) }) else { throw ComponentAdapterError.conflict }
    }

    func read(_ id: String, page: Int, version: String? = nil) async throws -> CJ {
        let raw = try await exchange(.design,["design_id":.string(id)])
        guard let design = raw["design"], design["id"] == .string(id),
              design["owner"]?["team_id"] == .string(scope.team), design["owner"]?["user_id"] == .string(scope.user)
        else { throw ComponentAdapterError.denied }
        guard let count = design["page_count"]?.intValue, page > 0, page <= count,
              let stamp = design["updated_at"]?.intValue, stamp > 0 else { throw ComponentAdapterError.invalid }
        if let version, version != String(stamp) { throw ComponentAdapterError.conflict }
        return .object(["id":.string(id),"title":.string(try Self.text(design["title"])),
            "page":.int(page),"pages":.int(count),"version":.string(String(stamp)),
            "link":try Self.link(design["urls"]?["edit_url"],design:id)])
    }

    func brand() async throws -> CJ? {
        guard let brand = scope.brand else { return nil }
        let page = try await exchange(.kits,["limit":.int(100)])
        guard let rows = page["items"]?.arrayValue, rows.count <= 100,
              rows.filter({ $0["id"] == .string(brand) }).count == 1 else { throw ComponentAdapterError.denied }
        return .string(brand)
    }

    func formats(_ id: String, _ page: Int) async throws -> [String] {
        let raw = try await exchange(.formats,["design_id":.string(id)])
        guard let formats = raw["formats"]?.objectValue else { throw ComponentAdapterError.invalid }
        return ["png","pdf"].filter { key in
            guard let value = formats[key], value.objectValue != nil else { return false }
            return value["page_numbers"] == nil || value["page_numbers"]?.list.contains(.int(page)) == true
        }
    }
}
