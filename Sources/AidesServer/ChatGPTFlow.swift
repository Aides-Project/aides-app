import AidesCore
import Foundation
import Vapor

struct ChatGPTFlow: Encodable, Sendable {
    let id: UUID
    let url: URL
    let expiresAt: Date
}

struct ChatGPTResponse: Decodable, Sendable, Equatable {
    let state: String
    let code: String?
    let clientID: String?
    let issuer: String?
    let denied: Bool

    func validate() throws {
        guard issuer == nil || issuer == "https://auth.openai.com",
              denied == (code == nil),
              code.map({ Self.printable($0, limit: 4096) }) ?? true,
              clientID.map({ Self.printable($0, limit: 256) && $0 != "dynamic_agent_client" }) ?? true
        else { throw Abort(.badRequest) }
    }

    private static func printable(_ value: String, limit: Int) -> Bool {
        (1...limit).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func parse(_ target: String) throws -> Self {
        guard target.utf8.count <= 12_288, target.hasPrefix("/auth/callback?"), !target.contains("#"),
              let items = URLComponents(string: target.replacingOccurrences(of: "+", with: "%20"),
                                        encodingInvalidCharacters: false)?.queryItems, items.count <= 64 else { throw Abort(.badRequest) }
        var values: [String: String] = [:]
        for item in items {
            guard !item.name.isEmpty, let value = item.value, values[item.name] == nil else { throw Abort(.badRequest) }
            values[item.name] = value
        }
        guard let state = values["state"], values["access_token"] == nil, values["id_token"] == nil,
              values["refresh_token"] == nil, values["client_secret"] == nil, values["code_verifier"] == nil,
              values["error"].map({ printable($0, limit: 256) }) ?? true else { throw Abort(.badRequest) }
        let result = Self(state: state, code: values["code"], clientID: values["client_id"],
                          issuer: values["iss"], denied: values["error"] != nil)
        try result.validate()
        return result
    }
}

enum ChatGPTFlowStatus: String, Encodable, Sendable {
    case pending, exchanging, connected, failed, cancelled, expired
}

private struct ChatGPTFlowIntent: Decodable {
    let replace: Bool
    let port: Int
    let expectedID: UUID?
    let expectedRevision: Int?
}

private struct CallbackTarget: Decodable {
    let callbackTarget: String
}

func registerChatGPTFlows(_ api: any RoutesBuilder, service: AidesService) {
    let flows = api.grouped("models", "chatgpt", "flows")
    flows.post { request in
        let device = try await service.authenticatedDevice(request)
        guard let data = request.body.data, data.readableBytes <= 1024,
              let object = try? JSONSerialization.jsonObject(with: Data(data.readableBytesView)) as? [String: Any],
              Set(object.keys).isSubset(of: ["replace", "port", "expectedID", "expectedRevision"])
        else { throw Abort(.badRequest) }
        let input = try decode(ChatGPTFlowIntent.self, request)
        let expected = try CloudExpectation(id: input.expectedID, revision: input.expectedRevision)
        guard input.replace == (expected.id != nil) else { throw Abort(.badRequest) }
        let flow = try await service.chatGPT.begin(deviceID: device, port: input.port,
                                                  replace: input.replace, expected: expected)
        return try json(flow)
    }
    flows.get(":id") { request in
        let device = try await service.authenticatedDevice(request)
        let status = try await service.chatGPT.status(id(request), deviceID: device)
        return try json(["status": status])
    }
    flows.delete(":id") { request in
        let device = try await service.authenticatedDevice(request)
        let status = try await service.chatGPT.status(id(request), deviceID: device, cancel: true)
        return try json(["status": status])
    }
    flows.post(":id", "finish") { request in
        let device = try await service.authenticatedDevice(request)
        let target = try decode(CallbackTarget.self, request)
        let response = try ChatGPTResponse.parse(target.callbackTarget)
        guard response == (try decode(ChatGPTResponse.self, request)) else { throw Abort(.badRequest) }
        do {
            let state = try await service.chatGPT.finish(id(request), deviceID: device, response: response)
            return try json(state)
        } catch let error as Abort {
            throw error
        } catch {
            // Never reflect token exchange errors or the callback into the paired API.
            throw Abort(.badGateway, reason: "ChatGPT could not connect. Start sign-in again.")
        }
    }
}

func requireLegacyChatGPTClient(_ request: Request, host: Host) throws {
    guard host.bind == "127.0.0.1", request.headers["host"] == ["127.0.0.1:\(host.port)"],
          ["Forwarded", "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto"].allSatisfy({
              request.headers[$0].isEmpty
          }) else { throw Abort(.conflict, reason: "Update Aides on this device to sign in to ChatGPT.") }
}
