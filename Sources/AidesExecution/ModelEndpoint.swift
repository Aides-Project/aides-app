import Foundation

extension ModelRequest {
    func modelEndpoint(
        route: String,
        acceptedBases: [String],
        officialHost: String? = nil
    ) throws -> URL {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw ModelExecutionError.invalidConfiguration
        }

        if let officialHost {
            guard scheme == "https", host == officialHost,
                  components.port == nil || components.port == 443 else {
                throw ModelExecutionError.invalidConfiguration
            }
        } else {
            guard scheme == "http" || scheme == "https",
                  ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) else {
                throw ModelExecutionError.invalidConfiguration
            }
        }

        let path = components.percentEncodedPath
        let normalized = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard normalized == route || acceptedBases.contains(normalized) else {
            throw ModelExecutionError.invalidConfiguration
        }

        components.path = route
        if host == "localhost" { components.host = "127.0.0.1" }
        guard let url = components.url else { throw ModelExecutionError.invalidConfiguration }
        return url
    }
}

struct WireMessage: Encodable {
    enum Content: Encodable {
        case text(String)
        case blocks([TextBlock])

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case let .text(text): try container.encode(text)
            case let .blocks(blocks): try container.encode(blocks)
            }
        }
    }

    struct TextBlock: Encodable {
        enum Kind: String, Encodable {
            case text
            case inputText = "input_text"
        }

        let type: Kind
        let text: String
    }

    let role: String
    let content: Content

    init(role: String, content: String) {
        self.init(role: role, content: .text(content))
    }

    init(_ message: ModelMessage) {
        self.init(role: message.role.rawValue, content: message.text)
    }

    private init(role: String, content: Content) {
        self.role = role
        self.content = content
    }

    static func encodeConversation(
        _ context: ModelContext, textBlockType: TextBlock.Kind? = nil
    ) throws -> [Self] {
        var messages = context.history.map(Self.init)
        let current = context.currentMessage
        let content: Content
        if let textBlockType {
            let material = try context.referenceBlocks()
            if material.isEmpty {
                content = .text(current.text)
            } else {
                let blocks = (material + [current.text]).map { TextBlock(type: textBlockType, text: $0) }
                content = .blocks(blocks)
            }
        } else {
            content = .text(try context.currentTextWithReferences())
        }
        messages.append(Self(role: current.role.rawValue, content: content))
        return messages
    }
}

extension ModelClient {
    func post<Input: Encodable, Response: Decodable>(
        _ endpoint: URL,
        payload: Input,
        headers: [String: String] = [:],
        expecting: Response.Type
    ) async throws -> (Response, Int) {
        let request = try modelPOST(endpoint, payload: payload, headers: headers)
        let response = try await exchange(request)
        try Task.checkCancellation()
        let body = try ModelTransport.decode(expecting, from: response)
        return (body, (request.httpBody?.count ?? 0) + response.body.count)
    }

    func modelPOST<Input: Encodable>(
        _ endpoint: URL, payload: Input, headers: [String: String], accept: String = "application/json"
    ) throws -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = try JSONEncoder().encode(payload)
        return request
    }
}
