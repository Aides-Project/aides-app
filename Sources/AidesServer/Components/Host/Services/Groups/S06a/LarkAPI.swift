import AidesCore
import Foundation

struct LarkAPI: Sendable {
    typealias Send = @Sendable (ServiceCommand, [String], [URLQueryItem]) async throws -> CJ
    let region: LarkRegion
    let operation: String
    let input: CJ
    let resource: String
    let tenant: String
    let folder: String
    let openID: String
    let binding: String
    let caller: String
    let requestID: UUID
    private let send: Send

    static func valid(_ value: String) -> Bool {
        value.wholeMatch(of:/[A-Za-z0-9_-]{1,128}/) != nil
    }

    init(region: LarkRegion, operation: String, input: CJ, selector: String?, settings: CJ,
         subject: String, binding: String, caller: String, requestID: UUID = UUID(),
         send: @escaping Send) throws {
        guard let resource = selector, input["resource"] == .string(resource),
              settings["resources"]?.strings.contains(resource) == true,
              settings["resourcePurposes"] == nil ||
                settings["resourcePurposes"]?[resource]?.strings.contains("display") == true,
              let fields = input.objectValue, fields.values.allSatisfy({ $0.stringValue != nil }),
              caller == "view" || (caller == "widget" && operation == "records"),
              !binding.isEmpty else { throw ComponentAdapterError.denied }
        let parts = resource.components(separatedBy:".")
        let identity = subject.components(separatedBy:":")
        guard parts.count == 3, parts[0] == region.rawValue,
              Self.valid(parts[1]), Self.valid(parts[2]),
              identity.count == 2, identity[0] == parts[1],
              identity[1].wholeMatch(of:/ou_[A-Za-z0-9_-]{1,128}/) != nil
        else { throw ComponentAdapterError.denied }
        if let route = region.routes().first(where: { $0.operation == operation }) {
            guard route.inputs.isSuperset(of:fields.keys) else { throw ComponentAdapterError.denied }
        }
        self.region = region
        self.operation = operation
        self.input = input
        self.resource = resource
        tenant = parts[1]
        folder = parts[2]
        openID = identity[1]
        self.binding = binding
        self.caller = caller
        self.requestID = requestID
        self.send = send
    }

    func request(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem] = []) async throws -> CJ {
        try Task.checkCancellation()
        return try await send(command,path,query)
    }

    func page() throws -> Int {
        guard let raw = input["page"]?.stringValue, !raw.isEmpty else { return 1 }
        guard let n = Int(raw), (1...20).contains(n), raw == String(n) else { throw ComponentAdapterError.invalid }
        return n
    }

    func result(_ items: [CJ], next: Int? = nil, extra: [String:CJ] = [:]) -> CJ {
        var output = extra
        if output["status"] == nil {
            output["status"] = .string(next == nil ? (items.isEmpty ? "empty" : "ok") : "partial")
        }
        output["resource"] = .string(resource)
        output["source"] = .string(region.rawValue)
        output["items"] = .array(items)
        output["asOf"] = .string(Date().ISO8601Format())
        if let next, next <= 20 { output["next"] = .string(String(next)) }
        return .object(output)
    }

    func identify() async throws {
        let identity = try await request(.get,["authen","v1","user_info"])
        guard identity["tenant_key"] == .string(tenant), identity["open_id"] == .string(openID)
        else { throw ComponentAdapterError.denied }
    }

    /// Cursors never leave this request. The visible page number replays the
    /// fresh, authorized prefix so a cursor cannot cross a folder or login.
    func listing(_ path: [String], parameters: [URLQueryItem], key: String, tokenKey: String,
                 count: Int, stop: ([CJ],Int,Bool) throws -> Bool) async throws {
        let endpoint = try ServiceEndpoint(official:region.origin)
        var pages = try ServicePagination(initial:endpoint.url(segments:["open-apis"] + path))
        var query = parameters + [.init(name:"page_size",value:String(count))]
        for index in 1...20 {
            let data = try await request(.get,path,query)
            guard let rows = data[key]?.arrayValue, rows.count <= count,
                  let more = data["has_more"]?.boolValue else { throw ComponentAdapterError.invalid }
            let token = data[tokenKey]?.stringValue ?? ""
            if more {
                guard !token.isEmpty, token.utf8.count <= 2048,
                      token.utf8.allSatisfy({ (33...126).contains($0) })
                else { throw ServiceTransportError.pagination }
                if index < 20 { try pages.advance(cursor:token) }
            }
            if try stop(rows,index,more) { return }
            guard more else { return }
            query = query.filter { $0.name != "page_token" } + [.init(name:"page_token",value:token)]
        }
        throw ComponentAdapterError.limit
    }

    func selectedFile(_ type: String) async throws -> LarkFile {
        guard let id = input["file"]?.stringValue, Self.valid(id) else { throw ComponentAdapterError.invalid }
        let matches = try await files(selected:id)
        guard let file = matches.files.first, file.type == type else { throw ComponentAdapterError.denied }
        return file
    }

    private func files(selected: String?) async throws -> (files:[LarkFile], next:Int?) {
        let target = try selected == nil ? page() : 1
        let query = input["query"]?.stringValue ?? ""
        guard selected != nil || query.utf8.count <= 512 else { throw ComponentAdapterError.invalid }
        var files = [LarkFile](), ids = Set<String>(), next: Int?
        try await listing(["drive","v1","files"],parameters:[.init(name:"folder_token",value:folder)],
                          key:"files",tokenKey:"next_page_token",count:50) { rows,index,more in
            for row in rows {
                guard let type = row["type"]?.stringValue else { throw ComponentAdapterError.invalid }
                guard type == "docx" || type == "bitable" else { continue }
                guard let id = row["token"]?.stringValue, ids.insert(id).inserted else {
                    throw ServiceTransportError.pagination
                }
                if let selected, selected != id { continue }
                let file = try LarkFile(row,region:region,folder:folder)
                if selected != nil || (target == index && (query.isEmpty || file.title.localizedCaseInsensitiveContains(query))) {
                    files.append(file)
                }
            }
            if selected != nil { return !files.isEmpty }
            if index == target && more { next = index + 1 }
            return index == target
        }
        return (files,next)
    }

    func search() async throws -> CJ {
        let listing = try await files(selected:nil)
        return result(listing.files.map(\.item),next:listing.next)
    }
}
