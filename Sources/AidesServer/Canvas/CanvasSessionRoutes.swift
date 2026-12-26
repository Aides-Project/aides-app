import AidesCore
import Foundation
import Vapor

func registerCanvasSessionRoutes(_ api: RoutesBuilder, service: AidesService) {
    let sessions = CanvasSessions(service: service)
    let group = api.grouped("chat", "canvas")
    for operation in ["start", "event", "stop"] {
        group.on(.POST, .constant(operation), body: .collect(maxSize: "4kb")) { request async throws -> Response in
            let device = try await service.authenticatedDevice(request)
            guard ChatProjection.enabled, let token = request.headers.bearerAuthorization?.token,
                  let body = request.body.data else { throw Abort(.forbidden) }
            let peer = CanvasPeer(device: device, credentialHash: Host.digest(token))
            let data = Data(body.readableBytesView)
            do {
                let output: CanvasOutput
                switch operation {
                case "start": output = try await sessions.start(canvasInput(data), peer: peer)
                case "event": output = try await sessions.event(canvasInput(data), peer: peer)
                default:
                    let stop: CanvasSessionStop = try canvasInput(data)
                    await sessions.stop(stop.sessionID, peer: peer)
                    return Response(status: .noContent)
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                let bytes = try encoder.encode(output.frame)
                guard bytes.count <= CanvasLimits.outputBytes else { throw CanvasRunnerError.limit }
                var headers = HTTPHeaders()
                headers.replaceOrAdd(name: .contentType, value: "application/json")
                headers.replaceOrAdd(name: .cacheControl, value: "no-store")
                headers.replaceOrAdd(name: "X-Content-Type-Options", value: "nosniff")
                headers.replaceOrAdd(name: CanvasSessionReceipt.header,
                                     value: try encoder.encode(output.receipt).base64EncodedString())
                let response = Response(status: .ok, headers: headers, body: .init(data: bytes))
                try await sessions.check(output.receipt.sessionID, peer: peer)
                return response
            } catch {
                _ = try await service.authenticatedDevice(request)
                // Never return compiler diagnostics, JS source, private state
                // or information about another device's live sessions.
                if case CanvasRunnerError.limit = error { throw Abort(.tooManyRequests, reason: "Canvas limit.") }
                if case CanvasRunnerError.unavailable = error {
                    throw Abort(.serviceUnavailable, reason: "Canvas runtime unavailable.")
                }
                throw Abort(.notFound, reason: "Canvas unavailable.")
            }
        }
    }
}

/// The wire is produced by the native client. Reject repeated members and
/// unknown fields at every level, including attempts to supply runner input.
func canvasInput<Value: Codable>(_ data: Data) throws -> Value {
    guard data.count <= 4096 else { throw ArtifactFileError.invalid }
    let object = try ComponentJSONDocument.decode(data, path: "canvas", maxDepth: 4,
                                                 unsignedNumberKeys: ["presentationRevision", "revision", "sequence"])
    let value = try JSONDecoder().decode(Value.self, from: data)
    guard try ComponentJSON.encoding(value) == object else { throw ArtifactFileError.invalid }
    return value
}
