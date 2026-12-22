import AidesCore
import Foundation

enum GmailMCPError: Error, Equatable {
    case rateLimited(Int?)
}

enum GmailMCPResponse {
    static func result(_ response: ServiceResponse, id: String, access: String, state: String?) throws -> CJ {
        let invalid = ComponentAdapterError.invalid
        switch response.status {
        case 200: break
        case 429: throw GmailMCPError.rateLimited(response.retryAfter)
        case 401, 403: throw ComponentAdapterError.denied
        default: throw ComponentAdapterError.failed
        }
        guard response.headers["mcp-session-id"] == nil,
              let media = response.headers["content-type"]?.split(separator:";").first?.lowercased(),
              String(data:response.body,encoding:.utf8) != nil else { throw invalid }
        let message: CJ
        switch media.trimmingCharacters(in:.whitespaces) {
        case "application/json": message = try decode(response.body)
        case "text/event-stream": message = try eventStream(response.body)
        default: throw invalid
        }
        guard message["jsonrpc"] == .string("2.0"), message["id"] == .string(id),
              message.objectValue?.count == 3, message["method"] == nil else { throw invalid }
        if message["error"] != nil { throw ComponentAdapterError.failed }
        guard let result = message["result"], result.objectValue != nil,
              !contains(result, access) else { throw invalid }
        // A second challenge can echo the existing state. It never reaches
        // the person or projection, and the driver terminates the operation.
        if result["resultType"] == .string("input_required") {
            if let requestState = result["requestState"]?.stringValue, !requestState.isEmpty,
               let form = result["inputRequests"], contains(form, requestState) { throw invalid }
        } else if let state, contains(result, state) { throw invalid }
        return result
    }

    private static func contains(_ value: CJ, _ secret: String) -> Bool {
        switch value {
        case .string(let text): text.contains(secret)
        case .object(let map): map.contains { $0.key.contains(secret) || contains($0.value, secret) }
        case .array(let list): list.contains { contains($0, secret) }
        default: false
        }
    }

    private static func decode(_ data: Data) throws -> CJ {
        guard let value = try? ComponentJSONDocument.decode(data, path:"gmail-mcp") else {
            throw ComponentAdapterError.invalid
        }
        return value
    }

    /// Only inert request-scoped notices may precede a single response.
    /// No streams are resumed, and no peer-initiated RPC is executed.
    private static func eventStream(_ data: Data) throws -> CJ {
        let invalid = ComponentAdapterError.invalid
        let normalized = String(decoding:data,as:UTF8.self)
            .replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n")
        var lines = [String](), result: CJ?, count = 0
        for line in normalized.split(separator:"\n",omittingEmptySubsequences:false) {
            if line.hasPrefix(":") || line == "event: message" || line == "event:message" { continue }
            if line.hasPrefix("data:") {
                guard lines.count < 4096 else { throw invalid }
                lines.append(String(line.dropFirst(5)))
                continue
            }
            guard line.isEmpty else { throw invalid }
            if lines.isEmpty { continue }
            guard result == nil, count < 32 else { throw invalid }
            count += 1
            let frame = try decode(Data(lines.joined(separator:"\n").utf8))
            lines.removeAll(keepingCapacity:true)
            if frame["id"] == nil {
                guard frame["jsonrpc"] == .string("2.0"), frame["result"] == nil, frame["error"] == nil,
                      [.string("notifications/progress"), .string("notifications/message")].contains(frame["method"])
                else { throw invalid }
            } else { result = frame }
        }
        guard lines.isEmpty, let result else { throw invalid }
        return result
    }
}
