import AidesCore
import Foundation

enum GroupX03c: ServiceAdapter {
    static let profile = "carddav"
    static let origin = "https://carddav.invalid"
    static let syncVersion = "carddav-v1"
    static let routes: [ServiceRoute] = {
        var routes = [ServiceRoute]()
        func add(_ op:String, _ args:Set<String>, _ scope:String? = nil, action:String = "read",
                 caller:String = "view", uses:Set<DataPurpose> = [.display]) {
            let fields = ["duplicates","create","update"].contains(op)
            var scopes: Set<String> = ["card.read"]
            if let scope { scopes.insert("card." + scope) }
            routes.append(ServiceRoute(profile:profile,operation:op,action:action,origin:origin,endpoint:.bound,
                methods:["appPassword"],scopes:scopes,callers:[caller],inputs:args.union(["resource"]),
                optionalScopes:fields ? ["card.phone","card.email"] : [],uses:uses))
        }
        let draft: Set<String> = ["name","organization","phone","email"]
        add("search",["query","offset"])
        add("lookup",["query","offset"],"agent",caller:"agent",uses:[.display,.localModel])
        add("phones",["id"],"phone")
        add("emails",["id"],"email",uses:[.display,.storage])
        add("duplicates",draft)
        add("create",draft.union(["review","separate"]),"create",action:"create")
        add("update",["id","selectedName","field","index","previous","value"],"update",action:"update")
        add("refresh",[],"sync",action:"refresh",caller:"automation",uses:[.display,.storage,.automation])
        add("status",[],"sync",caller:"widget")
        return routes
    }()

    /// Credentials may be shared across Areas. Optional fields on a write
    /// never substitute for choosing the corresponding field read here.
    static func bindingScopes(account: Set<String>, operations: [String], operation: String) throws -> Set<String> {
        let chosen = Set(operations)
        let selected = routes.filter { chosen.contains($0.operation) && $0.scopes.isSubset(of:account) }
        // Several routes share card.read. Check the exact operation as well.
        guard selected.contains(where:{ $0.operation == operation }),
              operation != "create" || chosen.contains("duplicates") else { throw ComponentAdapterError.denied }
        return Set(selected.flatMap(\.scopes))
    }

    static func references(_ account: HostAccount, binding: ComponentBinding, device: UUID,
                           selector: String) throws -> CardReferences {
        guard let endpoint = account.endpoint, let generation = binding.generation else {
            throw ComponentAdapterError.denied
        }
        return CardReferences(scope:[account.workspace.uuidString,account.owner.uuidString,
            account.installation.uuidString,account.id.uuidString,account.generation.uuidString,account.subject,
            endpoint,binding.area.uuidString,binding.id.uuidString,generation.uuidString,
            String(binding.version),device.uuidString,selector])
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        let account = try session.principal()
        // Viewing and rechecking a selection never requires retention.
        // Only a separately reviewed local draft can exercise storage.
        var route = session.route
        if route.operation == "emails" { route.uses.remove(.storage) }
        try route.requirePurposes(request.purposeGrant)
        guard request.profile == profile, account.entry == profile, account.declaration == profile,
              account.installation.uuidString == request.binding.component, request.binding.entry == profile,
              account.origin == origin, account.endpoint != nil, !account.expired,
              request.binding.enabled, request.binding.kind == .connector, request.operation["id"] == .string(route.operation),
              let operations = request.settings["operations"]?.strings,
              request.operation["connection"] == .string(profile), request.binding.generation != nil,
              let selector = request.selector, let resources = request.settings["resources"]?.arrayValue,
              resources.count == 1, resources.first?.stringValue?.utf8.elementsEqual(selector.utf8) == true,
              request.input["resource"] == nil || request.input["resource"]?.stringValue?.utf8.elementsEqual(selector.utf8) == true,
              request.caller != "agent" || request.localModel == true else { throw ComponentAdapterError.denied }
        let scopes = try bindingScopes(account:account.scopes,operations:operations,operation:route.operation)
        let dav = try DAVClient(session)
        let path = dav.scope.home + [selector]
        try dav.scope.check(path,collection:true)
        let op = session.route.operation
        if op == "refresh" {
            return try await dav.sync(path:path,queryVersion:syncVersion) { row in
                guard let etag = row.etag, row.properties["resourcetype"] == "" else {
                    throw ComponentAdapterError.invalid
                }
                return .object(["etag":.string(etag)])
            } project: { .object(["count":.int($0.count)]) }
        }
        if op == "status" {
            var snapshot = try await session.cachedSync(operation:"refresh",input:request.input,queryVersion:syncVersion)
            if snapshot == nil {
                // A rule may name the single selector explicitly or implicitly.
                let equivalent: CJ = request.input["resource"] == nil
                    ? .object(["resource":.string(selector)]) : .object([:])
                snapshot = try await session.cachedSync(operation:"refresh",input:equivalent,queryVersion:syncVersion)
            }
            guard let snapshot else { return .object(["items":.array([])]) }
            let time = Date(timeIntervalSince1970:TimeInterval(snapshot.lastRefresh)).ISO8601Format()
            return .object(["items":.array([.object(["time":.string(time),"stale":.bool(snapshot.stale)])])])
        }
        let refs = try references(account, binding: request.binding, device: request.device, selector: selector)
        let book = CardBook(dav:dav,path:path)
        return try await CardOperations(book:book,refs:refs,scopes:scopes).run(op,request.input)
    }
}

/// Narrow transport boundary. The caller supplies neither a path nor a URL.
/// Refetch raw bytes for selection and update to avoid REPORT transcoding.
struct CardBook: Sendable {
    let dav: DAVClient
    let path: [String]

    func access() async throws -> CardAccess {
        guard let row = try await dav.find(path:path,depth:0).first else { throw ComponentAdapterError.invalid }
        try row.requireReadable()
        guard row.canRead, row.properties["resourcetype"] == "addressbook" else { throw ComponentAdapterError.denied }
        let writable = (try? dav.scope.checkWritable(path + ["candidate.vcf"])) != nil
        return CardAccess(create:writable && row.canCreate,update:writable && row.canUpdate)
    }

    func matches(_ text:String) async throws -> [CardMatch] {
        let rows = try await dav.report(path:path,.contacts(text:text))
        return try rows.map(CardMatch.init)
    }

    func get(_ name:String) async throws -> ServiceResponse {
        try dav.scope.check(path + [name],object:true)
        return try await dav.session.send(.get,path:path + [name],limit:1 << 20)
    }

    func put(_ name:String, data:Data, etag:String?) async throws -> ServiceResponse {
        let target = path + [name]
        try dav.scope.checkWritable(target)
        if let etag {
            // A child may be read-only even in a writable collection.
            guard let row = try await dav.find(path:target,depth:0,collection:false).first else {
                throw ComponentAdapterError.conflict
            }
            try Self.checkObject(row,etag:etag)
        }
        return try await dav.put(path:target,data:data,etag:etag)
    }

    static func checkObject(_ row:DAVRow,etag:String) throws {
        try row.requireReadable()
        guard row.properties["resourcetype"] == "", row.canRead, row.canUpdate else {
            throw ComponentAdapterError.denied
        }
        guard row.etag == etag else { throw ComponentAdapterError.conflict }
    }
}

struct CardAccess: Sendable {
    let create, update: Bool
}

protocol CardStore: Sendable {
    func access() async throws -> CardAccess
    func matches(_ text:String) async throws -> [CardMatch]
    func get(_ name:String) async throws -> ServiceResponse
    func put(_ name:String,data:Data,etag:String?) async throws -> ServiceResponse
}

extension CardBook: CardStore {}
