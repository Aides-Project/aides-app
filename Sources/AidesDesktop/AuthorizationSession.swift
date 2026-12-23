import Foundation

extension ServerClient {
    /// A reconnect can retain the URL and device ID. Only the original lease
    /// may publish a delayed response into the visible workspace.
    @MainActor func belongsToSameLease(as other: ServerClient) -> Bool {
        guard let requests, let credential else { return false }
        return requests === other.requests && endpoint.url == other.endpoint.url &&
            credential.deviceID == other.credential?.deviceID
    }
}
