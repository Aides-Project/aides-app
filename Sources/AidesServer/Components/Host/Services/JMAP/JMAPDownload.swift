import AidesCore
import Foundation

extension JMAPClient {
    func download(blobID: String, limit: Int) async throws -> Data {
        guard scopes.contains("mail.attachment"), JMAPSession.validID(blobID)
        else { throw ComponentAdapterError.denied }
        guard (1...ServiceTransport.maximum).contains(limit) else { throw ComponentAdapterError.limit }
        // A recognized cross-origin download template is not authorization
        // to send the API token to it. Only use the optional same-origin API.
        guard let endpoint = service.download else { return try await blob(blobID, limit: limit) }
        let url = try endpoint.url(segments: [service.accountID, blobID, "attachment.bin"],
                                   query: [URLQueryItem(name: service.typeKey, value: "application/octet-stream")])
        let response = try await transport.send(endpoint, url: url, method: "GET",
            headers: ["Authorization": authorization(), "Accept": "application/octet-stream"], limit: limit,
            beforeWrite: check)
        try await check()
        if response.status == 429 { throw JMAPError.rateLimited(response.retryAfter) }
        try response.requireSuccess()
        guard response.status == 200, response.headers["content-range"] == nil else {
            throw ComponentAdapterError.invalid
        }
        return response.body
    }

    /// RFC 9404. Request one bounded range at a time. Never publish short,
    /// reordered, cross-account or inconsistent data, even on the final page.
    private func blob(_ id: String, limit: Int) async throws -> Data {
        guard service.blobGet else { throw ComponentAdapterError.unavailable }
        let using = [JMAPSession.core, JMAPSession.mail, JMAPSession.blob]
        var output = Data(), expected: Int?
        repeat {
            let count = min(1 << 20, (expected ?? limit) - output.count)
            let args: CJ = .object([
                "accountId":.string(service.accountID), "ids":.array([.string(id)]),
                "offset":.int(output.count), "length":.int(count),
                "properties":.array([.string("data:asBase64"),.string("size")])
            ])
            let call = CJ.array([.string("Blob/get"), args, .string("c0")])
            let body = try JSONEncoder().encode(CJ.object([
                "using":.array(using.map(CJ.string)), "methodCalls":.array([call])
            ]))
            guard body.count <= service.limits["maxSizeRequest"]?.intValue ?? (2 << 20) else {
                throw ComponentAdapterError.limit
            }
            let response = try await transport.send(service.endpoint, url: service.api, method: "POST",
                headers: ["Authorization": authorization(), "Content-Type":"application/json"],
                body: body, limit: count * 2 + 8192, beforeWrite: check)
            try await check()
            let data = try JMAPSession.json(response)
            guard let calls = data["methodResponses"]?.arrayValue, calls.count == 1,
                  let row = calls[0].arrayValue, row.count == 3, row[0] == .string("Blob/get"), row[2] == .string("c0"),
                  row[1]["accountId"] == .string(service.accountID), row[1]["notFound"] == .array([]),
                  let items = row[1]["list"]?.arrayValue, items.count == 1, items[0]["id"] == .string(id),
                  let size = items[0]["size"]?.intValue, (0...limit).contains(size), expected == nil || expected == size,
                  let encoded = items[0]["data:asBase64"]?.stringValue, let chunk = Data(base64Encoded: encoded),
                  chunk.count == min(count, size - output.count)
            else { throw ComponentAdapterError.invalid }
            expected = size
            output.append(chunk)
        } while output.count != expected
        return output
    }
}
