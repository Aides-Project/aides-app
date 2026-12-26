import AidesCore
import Foundation

/// A fixed transport for the lifetime of this request. The MCP channel has
/// neither a REST credential nor the ability to fetch a temporary image.
struct SlidesAPI: Sendable {
    typealias Send = @Sendable (ServiceCommand,[String],[URLQueryItem]) async throws -> ServiceResponse
    typealias Update = @Sendable (CJ) async throws -> ServiceResponse
    typealias Tool = @Sendable (String,[String:CJ]) async throws -> CJ
    enum Channel: Sendable {
        case human(Send,Update)
        case agent(Tool)
    }
    let id, scope: String
    let input: CJ
    let channel: Channel

    static func decode(_ response: ServiceResponse) throws -> CJ {
        switch response.status {
        case 400,404,410: throw ComponentAdapterError.conflict
        case 429,503: throw SyncFailure.rateLimited(seconds:response.retryAfter ?? 60)
        default: try response.requireSuccess()
        }
        guard [200,201].contains(response.status), OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(response.body,path:"slides"),
              value.objectValue != nil, value["error"] == nil else { throw ComponentAdapterError.invalid }
        return value
    }

    func create() async throws -> CJ {
        guard case .human(let send,_) = channel, id.isEmpty,
              let title = input["title"]?.stringValue, (1...200).contains(title.utf8.count),
              !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !title.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)
        else { throw ComponentAdapterError.denied }
        let fields = [URLQueryItem(name:"fields",value:"presentationId,title")]
        let created = try Self.decode(await send(.post(.object(["title":.string(title)])),[],fields))
        guard let file = created["presentationId"]?.stringValue, GoogleOfficeFile.valid(file),
              created["title"] == .string(title) else { throw ComponentAdapterError.unknown }
        let confirmed = try Self.decode(await send(.get,[file],fields))
        guard confirmed["presentationId"] == .string(file), confirmed["title"] == .string(title)
        else { throw ComponentAdapterError.unknown }
        return .object(["id":.string(file),"title":.string(title)])
    }

    func deck(_ fields: [String]) async throws -> SlidesDeck {
        guard GoogleOfficeFile.valid(id) else { throw ComponentAdapterError.denied }
        let raw: CJ
        switch channel {
        case .human(let send,_):
            raw = try Self.decode(await send(.get,[id],[.init(name:"fields",value:fields.joined(separator:","))]))
        case .agent(let tool):
            let data = try await tool("read_presentation",["presentationId":.string(id),"fields":.array(fields.map(CJ.string))])
            guard let content = data["content"] else { throw ComponentAdapterError.invalid }
            raw = content
        }
        return try SlidesDeck(raw,id:id)
    }

    func read(_ operation: String) async throws -> CJ {
        if operation == "outline" {
            let value = try await deck(SlidesDeck.outlineMask)
            return try value.outline(batch:input["batch"]?.intValue ?? 0)
        }
        let value = try await deck(SlidesDeck.identityMask)
        if operation == "open", case .human = channel {
            return .object(["id":.string(id),"link":.string("https://docs.google.com/presentation/d/" + id + "/edit")])
        }
        let slide = try input.field("slide")
        _ = try value.selected(slide)
        let fields = SlidesDeck.pageMask
        let page: CJ
        switch channel {
        case .human(let send,_):
            let query = [URLQueryItem(name:"fields",value:fields.joined(separator:","))]
            page = try Self.decode(await send(.get,[id,"pages",slide],query))
        case .agent(let tool):
            let result = try await tool("read_slide_page",["presentationId":.string(id),
                "pageId":.string(slide),"fields":.array(fields.map(CJ.string))])
            guard let content = result["content"] else { throw ComponentAdapterError.invalid }
            page = content
        }
        return try value.detail(page,slide:slide,batch:input["batch"]?.intValue ?? 0)
    }

    func change(commit: Bool) async throws -> CJ {
        let current = try await deck(SlidesDeck.editMask)
        let plan = try SlidesChange(current,input:input,scope:scope)
        guard commit else { return plan.preview }
        guard input["review"] == .string(plan.review) else { throw ComponentAdapterError.conflict }
        let reply: CJ
        switch channel {
        case .human(_,let update):
            reply = try Self.decode(await update(plan.body))
            guard reply["presentationId"] == .string(id) else { throw ComponentAdapterError.unknown }
        case .agent(let tool):
            var args = plan.body.objectValue ?? [:]
            args["presentationId"] = .string(id)
            reply = try await tool("update_presentation", args)
        }
        guard let responses = reply["replies"]?.arrayValue, responses.count == plan.requests.count,
              responses.allSatisfy({ $0.objectValue != nil && $0["error"] == nil }),
              plan.kind != "add" || responses.first?["createSlide"]?["objectId"] == .string(plan.slide)
        else { throw ComponentAdapterError.unknown }
        do {
            let next = try await deck(SlidesDeck.editMask)
            return try plan.verify(next)
        } catch { throw ComponentAdapterError.unknown }
    }
}
