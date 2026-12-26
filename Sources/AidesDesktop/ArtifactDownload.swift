import AidesCore
import Foundation

extension Workspace {
    func artifact(_ access: ArtifactAccess) async throws -> ArtifactDownload {
        guard let session = ChatSession(self), currentWorkspaceID == access.workspaceID,
              let message = access.owningMessage(in: state) else { throw CancellationError() }
        let result = try await authenticated().artifact(access)
        try Task.checkCancellation()
        guard session == ChatSession(self), currentWorkspaceID == access.workspaceID,
              message == access.owningMessage(in: state),
              result.expiresAt.map({ $0 > .now }) ?? true else { throw CancellationError() }
        return result
    }
}

extension ServerClient {
    @MainActor func artifact(_ access: ArtifactAccess) async throws -> ArtifactDownload {
        guard ChatPresentationMode.enabled, let requests, let credential, access.reference.revision > 0,
              access.purpose.allowsClientDownload else { throw CancellationError() }
        return try await requests.run {
            var request = URLRequest(url: endpoint.url.appending(path: "api/v1/chat/artifacts"))
            request.httpMethod = "POST"
            request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
            request.setValue(ChatPresentationProtocol.version, forHTTPHeaderField: ChatPresentationProtocol.header)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(access)
            let (bytes, response) = try await Self.session().bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw ServerError.invalidResponse
            }
            guard http.statusCode == 200 else {
                throw ServerError.response(status: http.statusCode, message: "Artifact unavailable.")
            }
            guard http.mimeType == "application/octet-stream",
                  let header = http.value(forHTTPHeaderField: ArtifactDescriptor.header),
                  header.utf8.count <= 2048, let raw = Data(base64Encoded: header),
                  let descriptor = try? JSONDecoder().decode(ArtifactDescriptor.self, from: raw),
                  descriptor.matches(access, length: http.expectedContentLength) else {
                throw ServerError.invalidResponse
            }
            var data = Data(capacity: descriptor.byteCount)
            for try await byte in bytes {
                guard data.count < descriptor.byteCount else { throw ServerError.invalidResponse }
                data.append(byte)
            }
            try Task.checkCancellation()
            guard let result = descriptor.verified(data, for: access) else { throw ServerError.invalidResponse }
            return result
        }
    }
}
