import AidesCore
import Foundation

enum ChatCanvasSessionError: LocalizedError {
    case runtime, limit, unavailable

    var errorDescription: String? {
        switch self {
        case .runtime:
            L10n.text("The host can’t run canvases safely right now. Choose Retry later.")
        case .limit:
            L10n.text("The canvas reached a runtime limit. Choose Retry later.")
        case .unavailable:
            // The host intentionally treats rejected scripts and inaccessible
            // works alike. Never present either as a confirmed diagnosis.
            L10n.text("This canvas can’t run. The draft may need a fix, or access may be unavailable. Select Retry.")
        }
    }

    func guidance(for document: CanvasDocument, archived: Bool) -> String {
        let reason = localizedDescription
        guard self != .runtime, !archived else { return reason }
        let next = document.isIndependentExample
            ? L10n.text("To request a fix, click the version number and describe the problem under “Ask for changes”.")
            : L10n.text("To request a new canvas, review the data again in Skills and references.")
        return reason + (DesktopLocalization.shared.language.resolved == .simplifiedChinese ? "" : " ") + next
    }
}

/// Never rebind an open work to a replacement connection. All stateful calls
/// are serialized by the player; reject concurrent calls here as well.
@MainActor
final class ChatCanvasSession: ChatCanvasConnection {
    private let context: ChatBlockContext
    private let work: CanvasWork
    private let attemptID = UUID()
    private var client: ServerClient?
    private var sessionID: UUID?
    private var sequence = 0
    private var stopped = false
    private var sending = false

    init(context: ChatBlockContext, document: CanvasDocument) {
        self.context = context
        self.work = document.work
    }

    func start() async throws -> CanvasFrame {
        try Task.checkCancellation()
        guard !stopped, context.isCurrent, client == nil, context.block.kind == "canvas",
              let workspaceID = context.scope.workspaceID, let revision = context.scope.revision,
              let reference = context.block.artifact else { throw CancellationError() }
        let access = ArtifactAccess(workspaceID: workspaceID, areaID: context.scope.areaID,
                                    chatID: context.chat.id, messageID: context.message.id,
                                    reference: reference, purpose: .run)
        let input = CanvasSessionStart(access: access, blockID: context.block.id,
                                       presentationRevision: revision, attemptID: attemptID)
        let client = try context.workspace.authenticated()
        self.client = client
        return try await execute(client, path: "start", body: input, reference: reference, sequence: 0)
    }

    func send(id: String, value: ComponentJSON) async throws -> CanvasFrame {
        try Task.checkCancellation()
        guard !stopped, !sending, context.isCurrent, let client, let sessionID,
              let reference = context.block.artifact else { throw CancellationError() }
        let event = CanvasEvent(id: id, value: value, sequence: sequence + 1)
        try work.validate(event: event, after: sequence)
        let input = CanvasSessionEvent(sessionID: sessionID, reference: reference, event: event)
        return try await execute(client, path: "event", body: input, reference: reference, sequence: event.sequence)
    }

    private func execute(_ client: ServerClient, path: String, body: some Encodable & Sendable,
                         reference: ArtifactRef, sequence: Int) async throws -> CanvasFrame {
        sending = true
        defer { sending = false }
        do {
            guard try client.belongsToSameLease(as: context.workspace.authenticated()) else {
                throw CancellationError()
            }
            let (receipt, frame) = try await client.canvasFrame(path, body: body, work: work)
            guard receipt.reference == reference, receipt.sequence == sequence,
                  sessionID.map({ $0 == receipt.sessionID }) ?? (sequence == 0) else {
                throw ChatCanvasSessionError.unavailable
            }
            self.sessionID = receipt.sessionID
            context.lifetime.limit(to: receipt.expiresAt)
            try Task.checkCancellation()
            guard !stopped, context.isCurrent, try client.belongsToSameLease(as: context.workspace.authenticated())
            else { throw CancellationError() }
            self.sequence = sequence
            return frame
        } catch {
            stop()
            if error is CancellationError { throw CancellationError() }
            if case ServerError.response(let status, _) = error {
                if status == 429 { throw ChatCanvasSessionError.limit }
                if status == 503 { throw ChatCanvasSessionError.runtime }
            }
            throw ChatCanvasSessionError.unavailable
        }
    }

    func stop() {
        stopped = true
        guard let client else { return }
        self.sessionID = nil
        self.client = nil
        Task { [attemptID] in await client.closeCanvas(attemptID) }
    }
}

extension ServerClient {
    /// Limit the reply before decoding. A server error body or redirect must
    /// never become a script error message in the chat.
    @MainActor func canvasFrame(_ path: String, body: some Encodable & Sendable,
                                work: CanvasWork) async throws -> (CanvasSessionReceipt, CanvasFrame) {
        guard ChatPresentationMode.enabled, let requests, let credential,
              path == "start" || path == "event" else { throw CancellationError() }
        return try await requests.run {
            let request = try canvasRequest(path, body: body, credential: credential)
            let (bytes, response) = try await Self.session().bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw ServerError.invalidResponse
            }
            guard http.statusCode == 200 else {
                throw ServerError.response(status: http.statusCode, message: "Canvas unavailable.")
            }
            guard http.value(forHTTPHeaderField: ChatPresentationProtocol.header) == ChatPresentationProtocol.version,
                  http.mimeType == "application/json", (1...Int64(CanvasLimits.outputBytes)).contains(http.expectedContentLength),
                  let header = http.value(forHTTPHeaderField: CanvasSessionReceipt.header),
                  header.utf8.count <= 1024, let raw = Data(base64Encoded: header),
                  let receipt = try? JSONDecoder().decode(CanvasSessionReceipt.self, from: raw),
                  receipt.expiresAt.map({ $0 > .now }) ?? true else { throw ServerError.invalidResponse }
            let size = Int(http.expectedContentLength)
            var data = Data(capacity: size)
            for try await byte in bytes {
                guard data.count < size else { throw ServerError.invalidResponse }
                data.append(byte)
            }
            try Task.checkCancellation()
            guard data.count == size else { throw ServerError.invalidResponse }
            let frame = try CanvasFrame.decode(data)
            try frame.validate(for: work, validators: .standard)
            try Task.checkCancellation()
            return (receipt, frame)
        }
    }

    @MainActor fileprivate func closeCanvas(_ id: UUID) async {
        guard let requests, let credential else { return }
        try? await requests.run {
            let request = try canvasRequest("stop", body: CanvasSessionStop(attemptID: id), credential: credential)
            let (bytes, response) = try await Self.session().bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw ServerError.invalidResponse
            }
            if http.statusCode == 401 { throw ServerError.response(status: 401, message: "Canvas unavailable.") }
        }
    }

    private func canvasRequest(_ path: String, body: some Encodable, credential: AccountCredential) throws -> URLRequest {
        var request = URLRequest(url: endpoint.url.appending(path: "api/v1/chat/canvas/" + path), timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        request.setValue(ChatPresentationProtocol.version, forHTTPHeaderField: ChatPresentationProtocol.header)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }
}
