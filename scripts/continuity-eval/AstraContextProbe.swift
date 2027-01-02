// Generated test target only. The entire Swift process runs with network
// denied. Only the strictly checked synthetic request body crosses the
// boundary to the separate, opt-in test runner. Never copy request headers.
#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct AstraContextProbe {
    @Test func run() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["AIDES_ASTRA_TRIAL"]), isDirectory: true)
        let variant = try #require(env["AIDES_ASTRA_CASE"])
        try #require(env["AIDES_ENABLE_MLX"] == "0" && env["OPENAI_API_KEY"] == nil)
        switch variant {
        case "history": try await Self.history(root: root, variant: variant)
        case "wait": try await Self.wait(root: root, variant: variant)
        case "direct", "joined", "retry": try await Self.lists(root: root, variant: variant)
        default: throw SubagentAPI.Failure.invalidFixture
        }
    }

    static func exchange(_ request: URLRequest, root: URL) async throws -> HTTPPayload {
        guard let call = ModelGateway.currentCallID, request.httpMethod == "POST",
              request.url?.absoluteString == "https://api.openai.com/v1/responses",
              let body = request.httpBody, !body.isEmpty,
              let payload = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              payload["model"] as? String == "gpt-6.3-astra", payload["store"] as? Bool == false,
              body.range(of: Data("offline-subagent-placeholder".utf8)) == nil else {
            throw SubagentAPI.Failure.unexpectedWire
        }
        let dir = root.appending(path: call.uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let status = dir.appending(path: "status")
        try Task.checkCancellation()
        try body.write(to: dir.appending(path: "body"), options: .atomic)
        let deadline = ContinuousClock.now.advanced(by: .seconds(150))
        defer {
            if Task.isCancelled { try? Data().write(to: dir.appending(path: "cancelled")) }
        }
        while !FileManager.default.fileExists(atPath: status.path) {
            guard ContinuousClock.now < deadline else { throw SubagentAPI.Failure.invalidResponse }
            try await Task.sleep(for: .milliseconds(15))
        }
        try Task.checkCancellation()
        guard let code = Int(try String(contentsOf: status, encoding: .utf8)),
              (100...599).contains(code) else { throw SubagentAPI.Failure.invalidResponse }
        let response = try Data(contentsOf: dir.appending(path: "response"))
        guard response.count <= ModelTransport.maximumResponseBytes else { throw ModelExecutionError.outputLimit }
        return HTTPPayload(statusCode: code, body: response)
    }
}
#endif
