import Foundation

/// Transport eligibility, independent of whether the host supports the new
/// account API. A loopback address cannot turn a remote session into a local one.
enum ComponentAccountChannel: Equatable {
    case local, remote

    init?(client: ServerClient, device: UUID?, local: Bool) {
        guard let device, let credential = client.credential,
              credential.deviceID == device, !credential.token.isEmpty,
              local == client.endpoint.isLoopback else { return nil }
        if local {
            self = .local
        } else {
            guard client.endpoint.url.scheme == "https" else { return nil }
            self = .remote
        }
    }
}

extension Workspace {
    var componentAccountChannel: ComponentAccountChannel? {
        guard isConnected, connectionError == nil, !hasPendingTransition,
              let client = try? authenticated() else { return nil }
        return ComponentAccountChannel(client: client, device: deviceID, local: isLocalMode)
    }
}
