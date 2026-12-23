import AidesCore
import Foundation

/// Snapshot the credential being edited, not the whole workspace revision.
/// Catalog refreshes must not invalidate a form, but a rotation on another Mac must.
struct CloudCredentialTarget: Equatable, Sendable {
    let id: UUID
    let revision: Int

    init(_ connection: CloudConnection) {
        id = connection.id
        revision = connection.credentialRevision ?? 0
    }

    var query: [URLQueryItem] {
        [URLQueryItem(name: "expectedID", value: id.uuidString),
         URLQueryItem(name: "expectedRevision", value: String(revision))]
    }

    static func check(_ expected: CloudConnection?, for method: CloudConnectionMethod, in state: AppState) throws {
        let current = state.cloudConnections?.first { $0.method == method }
        guard expected.map(Self.init) == current.map(Self.init), expected == nil || expected?.method == method else {
            throw StorageError("The connection changed. Refresh the list and try again.")
        }
    }
}

struct CloudKeyForm: Encodable, Sendable {
    let apiKey: String
    let replace: Bool
    let expectedID: UUID?
    let expectedRevision: Int?

    init(taking value: inout String, replacing connection: CloudConnection?) {
        apiKey = value.trimmed
        value = ""
        let target = connection.map(CloudCredentialTarget.init)
        replace = target != nil
        expectedID = target?.id
        expectedRevision = target?.revision
    }

    /// Never put a provider response or transport detail in a credential form.
    static func failure(_ error: Error) -> String {
        guard case let ServerError.response(status, message) = error else {
            return "Could not reach the workspace host. Check the connection and reload."
        }
        switch status {
        case 400: return "Enter the provider’s API key."
        case 409: return "The connection changed. Refresh the list and try again."
        case 422 where message == "No supported text models are available for this connection.": return message
        case 422: return "The provider rejected this key. Check the key and try again."
        case 429: return "The provider is busy. Try again later."
        default: return "The provider could not be reached. Try again."
        }
    }
}

extension ServerEndpoint {
    func permitsModelCredentials(local: Bool) -> Bool {
        url.scheme == "https" || (local && isLoopback)
    }
}

extension Workspace {
    var cloudSession: ChatSession? {
        guard let session = ChatSession(self) else { return nil }
        if isPreview { return session }
        guard let client = try? authenticated(), client.requests != nil,
              client.credential?.deviceID == deviceID,
              client.endpoint.permitsModelCredentials(local: isLocalMode) else { return nil }
        return session
    }


    var cloudCredentialLocation: String {
        if cloudSession == nil { return L10n.text("Reconnect to the workspace host to manage model credentials. Remote connections require HTTPS.") }
        if isLocalMode { return L10n.text("This Mac stores the credentials and sends model requests for the workspace.") }
        let source = deviceID.map { deviceLabel($0) } ?? L10n.text("This Mac")
        let host = files.board.host.map { deviceLabel($0) } ?? (address + " · " + L10n.text("Workspace host"))
        return L10n.text("Connecting from \(source). \(host) stores credentials and sends model requests.")
    }
}
