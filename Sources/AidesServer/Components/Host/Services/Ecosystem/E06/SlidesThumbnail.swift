import AidesCore
import Foundation

/// Signed thumbnail URLs grant access to anyone holding the URL. Consume a
/// fresh ticket in memory for the native preview only, never in the model.
struct SlidesThumbnail {
    let width, height: Int
    let ticket: String
    static let hosts: Set<String> = ["lh3.googleusercontent.com","lh4.googleusercontent.com",
                                     "lh5.googleusercontent.com","lh6.googleusercontent.com"]
    init(_ value: CJ, agent: Bool) throws {
        guard let width = value[agent ? "widthPx" : "width"]?.intValue,
              let height = value[agent ? "heightPx" : "height"]?.intValue,
              (1...200).contains(width), (1...200).contains(height),
              let url = value["contentUrl"]?.stringValue, url.utf8.count <= 8192,
              let parts = URLComponents(string:url,encodingInvalidCharacters:false),
              parts.scheme == "https", let host = parts.host, Self.hosts.contains(host),
              parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.path.count > 1, let endpoint = try? ServiceEndpoint(official:"https://" + host),
              (try? endpoint.validate(url)) != nil
        else { throw ComponentAdapterError.denied }
        self.width = width
        self.height = height
        ticket = url
    }

    func png(_ response: ServiceResponse) throws -> Data {
        if [401,403,404,410].contains(response.status) { throw ComponentAdapterError.conflict }
        try response.requireSuccess()
        let data = response.body
        guard response.status == 200, response.headers["content-type"]?.lowercased() == "image/png",
              (33...524288).contains(data.count),
              data.starts(with:[137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82]),
              data[16..<20].reduce(0,{ $0*256 + Int($1) }) == width,
              data[20..<24].reduce(0,{ $0*256 + Int($1) }) == height
        else { throw ComponentAdapterError.invalid }
        return data
    }
}

extension SlidesAPI {
    func thumbnail(fetch: @Sendable (String) async throws -> ServiceResponse,
                   check: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        let slide = try input.field("slide")
        let selected = try await deck(SlidesDeck.identityMask)
        _ = try selected.selected(slide)
        switch channel {
        case .agent(let tool):
            let data = try await tool("read_slide_page_thumbnail",["presentationId":.string(id),"pageId":.string(slide),
                "thumbnailProperties":.object(["mimeType":.string("PNG"),"thumbnailSize":.string("SMALL")])])
            let image = try SlidesThumbnail(data,agent:true)
            return .object(["slide":.string(slide),"width":.int(image.width),"height":.int(image.height)])
        case .human(let send,_):
            let query = [URLQueryItem(name:"thumbnailProperties.mimeType",value:"PNG"),
                         URLQueryItem(name:"thumbnailProperties.thumbnailSize",value:"SMALL")]
            let data = try Self.decode(await send(.get,[id,"pages",slide,"thumbnail"],query))
            let image = try SlidesThumbnail(data,agent:false)
            try await check()
            let bytes = try image.png(await fetch(image.ticket))
            let preview = try await FilePreviewHost.project(name:"slide.png",page:1,token:"inline",check:check) { limit in
                guard bytes.count <= limit else { throw ComponentAdapterError.limit }
                return bytes
            }
            try await check()
            return .object(["name":.string("slide.png"),"kind":.string("staged"),"mediaType":.string("image/png"),
                            "size":.int(bytes.count),"preview":preview])
        }
    }
}
