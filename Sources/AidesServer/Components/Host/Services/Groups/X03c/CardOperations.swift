import AidesCore
import Foundation

struct CardMatch: Sendable {
    let leaf, name, organization, tag: String

    init(_ row:DAVRow) throws {
        try row.requireReadable()
        guard let text = row.properties["address-data"] else { throw ComponentAdapterError.invalid }
        let card = try CardDocument(text)
        leaf = row.name
        name = card.name
        organization = card.organization
        tag = row.properties["getetag"] ?? ""
    }

    var summary: [String:CJ] { ["name":.string(name),"organization":.string(organization)] }
    var checksum: String {
        get throws { try TaskBasis.fingerprint([leaf,name,organization,tag]) }
    }
}

struct CardOperations: Sendable {
    let book: any CardStore
    let refs: CardReferences
    let scopes: Set<String>

    func run(_ op:String,_ input:CJ) async throws -> CJ {
        guard let route = GroupX03c.routes.first(where: { $0.operation == op }),
              route.scopes.isSubset(of:scopes), let fields = input.objectValue,
              Set(fields.keys).subtracting(["resource"]) == route.inputs.subtracting(["resource"])
        else { throw ComponentAdapterError.denied }
        switch op {
        case "search","lookup": return try await search(input,agent:op == "lookup")
        case "duplicates","create": return try await review(input,create:op == "create")
        case "phones","emails","update": return try await selected(input,op:op)
        default: throw ComponentAdapterError.denied
        }
    }

    private func requireDisplay(_ values:String...) throws {
        guard values.allSatisfy({ CardLookupSafety.mayDisplay($0,scopes:scopes) }) else {
            throw ComponentAdapterError.denied
        }
    }

    private func matches(_ query:String) async throws -> [CardMatch] {
        try CardDocument.check(query,max:128)
        guard !query.trimmingCharacters(in:.whitespaces).isEmpty, query.utf8.count <= 256 else {
            throw ComponentAdapterError.invalid
        }
        let rows = try await book.matches(query)
        guard rows.count <= 256, Set(rows.map(\.leaf)).count == rows.count else {
            throw ComponentAdapterError.limit
        }
        // A provider that ignores the REPORT filter must not supply a page
        // of unrelated contacts to either a model or a duplicate review.
        let options: String.CompareOptions = [.caseInsensitive,.diacriticInsensitive,.widthInsensitive]
        guard rows.allSatisfy({ row in
            row.name.range(of:query,options:options) != nil || row.organization.range(of:query,options:options) != nil
        }) else { throw ComponentAdapterError.invalid }
        // Do not omit hidden matches: that would change pagination and could
        // turn a duplicate into a seemingly safe create. Recheck on approval.
        for row in rows { try requireDisplay(row.name,row.organization) }
        return rows.sorted { $0.leaf < $1.leaf }
    }

    private func search(_ input:CJ,agent:Bool) async throws -> CJ {
        guard let query = input["query"]?.stringValue, let offset = input["offset"]?.intValue,
              (0...248).contains(offset), offset % 8 == 0 else { throw ComponentAdapterError.invalid }
        try requireDisplay(query)
        if agent && !CardLookupSafety.allows(query) { throw ComponentAdapterError.denied }
        if !agent && query.isEmpty { return .object(["items":.array([]),"next":.int(-1)]) }
        let access = try await book.access()
        let rows = try await matches(query)
        let selected = try rows.dropFirst(offset).prefix(8).map { row -> CJ in
            if agent && !(CardLookupSafety.allows(row.name) && CardLookupSafety.allows(row.organization)) {
                throw ComponentAdapterError.denied
            }
            var fields = row.summary
            if !agent {
                let tag = DAVRow.strong(row.tag) && row.tag.utf8.count <= 128 ? row.tag : nil
                fields["id"] = .string(try refs.issue("card",name:row.leaf,checksum:row.checksum,revision:tag))
                fields["writable"] = .bool(access.update && scopes.contains("card.update") && tag != nil)
            }
            return .object(fields)
        }
        return .object(["items":.array(selected),"next":.int(offset+8 < rows.count ? offset+8 : -1)])
    }

    private func requireField(_ field:String) throws {
        if ["email","phone"].contains(field), !scopes.contains("card." + field) {
            throw ComponentAdapterError.denied
        }
    }

    private func review(_ input:CJ,create:Bool) async throws -> CJ {
        guard let name = input["name"]?.stringValue, let org = input["organization"]?.stringValue,
              let phone = input["phone"]?.stringValue, let email = input["email"]?.stringValue else {
            throw ComponentAdapterError.invalid
        }
        try requireDisplay(name,org)
        if !phone.isEmpty { try requireField("phone") }
        if !email.isEmpty { try requireField("email") }
        let approval = create ? try refs.resolve("draft",token:input.field("review")) : nil
        let id: UUID
        if let approval {
            guard let reviewed = UUID(uuidString:approval.name) else { throw ComponentAdapterError.invalid }
            id = reviewed
        } else { id = UUID() }
        let card = try CardDocument.create(id:id,name:name,organization:org,phone:phone,email:email)
        let access = try await book.access()
        guard !create || access.create else { throw ComponentAdapterError.denied }
        let candidates = try await matches(name)
        guard candidates.count <= 16 else { throw ComponentAdapterError.limit }
        let check = try TaskBasis.fingerprint([ComponentAdapterHost.digest(card.data)] + candidates.map { try $0.checksum })
        if let approval {
            guard check == approval.checksum,
                  input["separate"]?.boolValue == !candidates.isEmpty else { throw ComponentAdapterError.conflict }
            // A repeated approval targets exactly the same If-None-Match URI.
            return try await save(id.uuidString + ".vcf",card:card,etag:nil)
        }
        let review = try refs.issue("draft",name:id.uuidString,checksum:check)
        return .object(["items":.array(candidates.map { .object($0.summary) }),
                        "review":.string(review),"hasDuplicates":.bool(!candidates.isEmpty)])
    }

    private func selected(_ input:CJ,op:String) async throws -> CJ {
        let token = try refs.resolve("card",token:input.field("id"))
        let field = try op == "update" ? input.field("field") : (op == "phones" ? "phone" : "email")
        try requireField(field)
        let access = try await book.access()
        guard op != "update" || access.update else { throw ComponentAdapterError.denied }
        let response = try await book.get(token.name)
        if response.status == 404 { throw ComponentAdapterError.conflict }
        try response.requireSuccess()
        guard response.status == 200, let bytes = String(data:response.body,encoding:.utf8) else {
            throw ComponentAdapterError.invalid
        }
        let card = try CardDocument(bytes)
        let fresh = response.headers["etag"] ?? ""
        guard try TaskBasis.fingerprint([token.name,card.name,card.organization,fresh]) == token.checksum
        else { throw ComponentAdapterError.conflict }
        try requireDisplay(card.name,card.organization)
        let writable = access.update && scopes.contains("card.update") && card.editable && token.revision != nil && DAVRow.strong(fresh)
        if op != "update" {
            let values = try card.details(field).enumerated().map { i, row -> CJ in
                try requireDisplay(row.label,row.value)
                return .object(["index":.int(i+1),"label":.string(row.label),"value":.string(row.value)])
            }
            return .object(["items":.array(values),"writable":.bool(writable)])
        }
        guard writable, let original = token.revision, let selected = input["selectedName"]?.stringValue, card.name.utf8.elementsEqual(selected.utf8),
              let index = input["index"]?.intValue, let previous = input["previous"]?.stringValue,
              let value = input["value"]?.stringValue else { throw ComponentAdapterError.denied }
        if field == "name" || field == "organization" { try requireDisplay(value) }
        // The approved reference checksum verified the exact original strong
        // tag above. The conditional PUT also covers edits after this GET.
        let draft = SyncDraft(id:token.name,baseVersion:original,content:input)
        let tag = try draft.compare(remote:.object(["id":.string(token.name)]),version:fresh).requireStrongETag()
        let changed = try card.changing(field:field,index:index,previous:previous,value:value)
        return try await save(token.name,card:changed,etag:tag)
    }

    private func save(_ name:String,card:CardDocument,etag:String?) async throws -> CJ {
        try Task.checkCancellation()
        let response = try await book.put(name,data:card.data,etag:etag)
        if response.status == 412 {
            // Discard the stale projection. Do not publish newer fields under
            // the old review, nor replay the request with the new validator.
            _ = try? await book.get(name)
            throw ComponentAdapterError.conflict
        }
        try response.requireSuccess()
        guard [200,201,204].contains(response.status) else { throw ComponentAdapterError.unknown }
        let readback = try await book.get(name)
        guard readback.status == 200, let tag = readback.headers["etag"], DAVRow.strong(tag),
              tag != etag, response.headers["etag"].map({ $0 == tag }) != false,
              readback.body == card.data else { throw ComponentAdapterError.unknown }
        return .object(["verified":.bool(true)])
    }
}
