import AidesCore
import Foundation

extension ServiceSession {
    /// Trusted adapters first check the selector and arguments specific to
    /// their operation. Only fixed host-reviewed descriptor pins come here.
    /// readOnly is for an independently pinned preflight/read-back tool within
    /// a write-capable route. It can never enable a write on a read route.
    func remoteMCP(path: [String] = [], tool: String, schemaDigest: String, arguments: [String:CJ],
                   readOnly: Bool = false) async throws -> CJ {
        let target = try endpoint()
        let url = try target.url(segments:path)
        guard route.methods == ["oauth"], try principal().method == "oauth",
              ["read","create","update","send","delete"].contains(route.action),
              schemaDigest.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw ComponentAdapterError.denied }
        switch route.endpoint {
        case .bound:
            guard route.profile == "homeassistant", path == ["api","mcp","assist"] else {
                throw ComponentAdapterError.denied
            }
        case .official:
            guard !target.privateNetwork else { throw ComponentAdapterError.denied }
            if route.profile == HubSpotReview.id || target.host == "mcp.hubspot.com" {
                try HubSpotMCP.requireTransport(self,url:url,tool:tool,digest:schemaDigest)
            } else if !url.absoluteString.hasPrefix(route.origin + "/") {
                throw ComponentAdapterError.denied
            }
        default: throw ComponentAdapterError.denied
        }
        let writing = !readOnly && route.action != "read"
        try await check()
        let access = try await MCPAuthorization.bearer(for:url,session:self)
        let verify: @Sendable () async throws -> Void = {
            try await check()
            guard try await MCPAuthorization.bearer(for:url,session:self) == access else {
                throw ComponentAdapterError.denied
            }
        }
        let client = RemoteMCPClient(exchange: { frame, mutation in
            guard let method = frame.httpMethod, ["POST","DELETE"].contains(method), frame.url == url,
                  !mutation || writing else { throw ComponentAdapterError.denied }
            var headers = frame.allHTTPHeaderFields ?? [:]
            headers["Authorization"] = "Bearer " + access
            let response: ServiceResponse
            do {
                response = try await transport.send(target,url:url,method:method,headers:headers,
                    body:frame.httpBody,limit:RemoteMCPResponse.limit,timeout:Int(frame.timeoutInterval),
                    beforeWrite: {
                        try await verify()
                        if mutation { try await beginRemoteMCPMutation() }
                    })
            } catch ServiceTransportError.limit { throw ComponentAdapterError.limit }
            if [401,403].contains(response.status), let header = response.headers["www-authenticate"] {
                try await MCPAuthorization.challenge(header,session:self)
            }
            guard let http = HTTPURLResponse(url:url,statusCode:response.status,httpVersion:nil,
                                            headerFields:response.headers) else { throw ComponentAdapterError.invalid }
            if response.status == 200, !response.body.isEmpty {
                _ = try RemoteMCPResponse.decode(response.body,mime:http.mimeType,excluding:[access])
            }
            return (response.body,http)
        }, check:verify)
        do {
            return try await client.call(url:url,tool:tool,schemaDigest:schemaDigest,arguments:arguments,write:writing)
        } catch {
            if writing && possibleMutation {
                uncertainSpecializedMutation()
                throw ComponentAdapterError.unknown
            }
            throw error
        }
    }
}
