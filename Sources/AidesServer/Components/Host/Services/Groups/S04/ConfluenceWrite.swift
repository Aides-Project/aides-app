import AidesCore
import Foundation

struct ConfluenceMissing: Error {}

extension ConfluenceAPI {
    struct Review: Sendable {
        let page: ConfluencePage
        let visibility, fingerprint: String
    }

    /// The v2 restriction state covers direct permissions only. Also pin
    /// ancestors' ACLs, including restrictions inherited above the page root.
    /// Only a digest leaves this check. No ancestor text or principal is shown.
    private func visibility(_ chain: [String]) async throws -> (String,String) {
        guard !chain.isEmpty, chain.count <= 12 else { throw ComponentAdapterError.limit }
        var grants = [CJ](), limited = false
        for id in chain {
            let path = scope.v2 + ["pages",id]
            let state = try await send(.get,path + ["restriction-state"],[])
            guard let name = state["state"]?.stringValue,
                  ["OPEN","EDIT_RESTRICTED","VIEW_RESTRICTED"].contains(name) else { throw ComponentAdapterError.denied }
            limited = limited || name == "VIEW_RESTRICTED"
            let people = try await send(.get,path + ["permissions"],[.init(name:"limit",value:"250")])
            guard let entries = people["results"]?.arrayValue, entries.count < 250,
                  people["_links"]?["next"] == nil else { throw ComponentAdapterError.limit }
            let principals = try entries.map { entry -> String in
                guard let op = entry["operation"]?.stringValue, ["read","update"].contains(op),
                      let kind = entry["principal"]?["principalType"]?.stringValue, ["user","group"].contains(kind),
                      let principal = entry["principal"]?["principalId"]?.stringValue, !principal.isEmpty
                else { throw ComponentAdapterError.invalid }
                return try TaskBasis.fingerprint([op,kind,principal])
            }
            grants.append(.array([.string(id),state,.array(principals.sorted().map(CJ.string))]))
        }
        return (limited ? "restricted" : "space", try TaskBasis.fingerprint(grants))
    }

    /// Asking for a draft can return the current page. Refuse a divergent
    /// parallel copy as well as an ambiguous missing/forbidden response.
    private func compareDraft(_ page: ConfluencePage) async throws {
        let raw = try await send(.get,scope.v2 + ["pages",page.id],
            [.init(name:"body-format",value:"atlas_doc_format"),.init(name:"get-draft",value:"true")])
        guard let state = raw["status"]?.stringValue, ["current","draft"].contains(state)
        else { throw ComponentAdapterError.conflict }
        let draft = try ConfluencePage(raw,scope:scope,id:page.id,state:state,content:true)
        guard draft.parent == page.parent, draft.title == page.title, draft.body?.raw == page.body?.raw,
              draft.version == page.version else { throw ComponentAdapterError.conflict }
    }

    func review(_ space: Space) async throws -> Review {
        let publish = scope.mode == "publish"
        let page = try await checked(scope.id,draft:publish,content:scope.mode != "save")
        let chain = try await ancestors(page)
        if publish {
            guard page.id != scope.root, page.author == scope.subject, page.version == 1,
                  page.body?.editable == true else { throw ComponentAdapterError.conflict }
            // Publication is limited to a newly created, never-published child.
            // Do not interpret a concurrent draft of a live page as a new one.
            do {
                _ = try await fetch(page.id)
                throw ComponentAdapterError.conflict
            } catch is ConfluenceMissing {}
        } else if scope.mode == "update" {
            guard page.body?.editable == true else { throw ComponentAdapterError.conflict }
        }
        let (audience,acl) = try await visibility(chain + [page.id])
        if scope.mode == "update" { try await compareDraft(page) }
        let visibility = "\(audience) · \(space.key) · \(scope.mode == "save" ? page.id : page.parent)"
        let token = try TaskBasis.fingerprint([scope.binding,scope.subject,scope.resource,scope.mode,space.site,space.name,
            page.id,page.parent,page.title,page.state,String(page.version),page.updated,acl,
            try TaskBasis.fingerprint(page.body?.raw ?? .null)])
        return Review(page:page,visibility:visibility,fingerprint:token)
    }

    func preview(_ space: Space) async throws -> CJ {
        let check = try await review(space)
        var fields = row(check.page,space:space)
        fields["visibility"] = .string(check.visibility)
        fields["review"] = .string(try await ConfluenceGate.shared.issue(check.fingerprint))
        return result(space,rows:[.object(fields)])
    }

    func commit(_ space: Space) async throws -> CJ {
        guard ["save","publish","update"].contains(scope.operation) else { throw ComponentAdapterError.denied }
        let live = try await review(space)
        let page = live.page
        let draft = SyncDraft(id:page.id,baseVersion:scope.text("version"),content:scope.input)
        try draft.compare(remote:.object(["id":.string(page.id)]),version:String(page.version)).requireUnchanged()
        guard live.visibility == scope.text("visibility")
        else { throw ComponentAdapterError.conflict }
        let title = scope.text("title"), body = scope.text("body")
        let creating = scope.mode == "save"
        let status = creating ? "draft" : "current"
        let expectedVersion = scope.mode == "update" ? page.version + 1 : 1
        let path = scope.v2 + ["pages"]
        var data: [String:CJ] = ["status":.string(status),"title":.string(title)]
        let reply: CJ
        if creating {
            data["spaceId"] = .string(scope.space)
            data["parentId"] = .string(page.id)
            data["body"] = try ConfluenceDocument.body(body)
            try await ConfluenceGate.shared.consume(scope.text("review"),matching:live.fingerprint)
            reply = try await send(.post(.object(data)),path,[])
        } else {
            guard title == page.title, let document = page.body else { throw ComponentAdapterError.conflict }
            data["id"] = .string(page.id)
            data["version"] = .object(["number":.int(expectedVersion)])
            if scope.mode == "publish" {
                guard document.plain.utf8.elementsEqual(body.utf8) else { throw ComponentAdapterError.conflict }
                let raw = try JSONEncoder().encode(document.raw)
                data["body"] = .object(["representation":.string("atlas_doc_format"),
                                       "value":.string(String(decoding:raw,as:UTF8.self))])
            } else {
                data["body"] = try ConfluenceDocument.body(body,appendTo:document)
            }
            try await ConfluenceGate.shared.consume(scope.text("review"),matching:live.fingerprint)
            reply = try await send(.replace(.object(data)),path + [page.id],[])
        }
        guard let id = reply["id"]?.stringValue, creating ? id != page.id : id == page.id,
              reply["status"] == .string(status), reply["spaceId"] == .string(scope.space)
        else { throw ComponentAdapterError.unknown }
        let saved = try await checked(id,draft:creating)
        let expected = (scope.mode == "update" ? page.body?.lines ?? [] : []) + body.components(separatedBy:"\n")
        guard saved.title == title, saved.parent == (creating ? page.id : page.parent),
              saved.version == expectedVersion, saved.body?.lines == expected, saved.body?.editable == true
        else { throw ComponentAdapterError.unknown }
        if creating {
            guard saved.author == scope.subject else { throw ComponentAdapterError.unknown }
            do {
                _ = try await fetch(id)
                throw ComponentAdapterError.unknown
            } catch is ConfluenceMissing {}
        }
        return result(space,rows:[.object(row(saved,space:space))])
    }
}
