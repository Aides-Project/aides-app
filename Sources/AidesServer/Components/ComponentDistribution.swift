import AidesCore
import Foundation

private final class ReleaseSession: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let source = task.originalRequest?.url, let next = request.url,
              ComponentDistribution.allowsRedirect(from: source, to: next) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

struct ComponentDistribution: Sendable {
    // Catalog and archive retrieval are pinned to the exact signed registry location.
    static func allowsRedirect(from source: URL, to target: URL) -> Bool { false }

    var keys = OfficialCatalog.trustedKeys
    var fetch: @Sendable (String) async throws -> Data = { path in
        guard let url = URL(string:path), url.scheme == "https", url.host == "registry.aides.dev",
              url.port == nil, url.user == nil, url.password == nil else { throw StorageError("Invalid release location.") }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration:config,delegate:ReleaseSession(),delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        let (stream,response) = try await session.bytes(from:url)
        let limit = path == ComponentDistribution.oauthURL ? 2 * OAuthServiceSnapshot.maximumBytes : 5_242_880
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= limit,
              response.url == url else {
            throw StorageError("Release unavailable.")
        }
        var result = Data()
        for try await byte in stream {
            guard result.count < limit else { throw StorageError("Release too large.") }
            result.append(byte)
        }
        return result
    }

    /// All path components derive from the verified catalog. No caller-supplied URL.
    func download(_ item: CJ, advertised: CJ?,
                  onOAuth: (@Sendable () async throws -> Void)? = nil) async throws -> (LocalImport, ComponentOrigin) {
        let id = try item.field("id")
        let version = try item.field("version")
        let filename = try item.field("filename")
        guard PackageContract.validID(id), version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
              filename == id + "-" + version + ".zip", let repositoryID = item["repositoryID"]?.intValue,
              let size = item["size"]?.intValue, (1...5_242_880).contains(size) else { throw OfficialCatalog.invalid }
        let bytes = try await fetch("https://registry.aides.dev/packages/" + id + "/" + version + "/" + filename)
        let digest = try item.field("digest")
        guard bytes.count == size, LocalImport.digest(bytes) == digest else { throw OfficialCatalog.invalid }
        let package = try ComponentArchive.unpack(bytes)
        if try CatalogDeclarations.verify(item, package: package, advertised: advertised) {
            try await onOAuth?()
        }
        return (package, ComponentOrigin(repository: try item.field("repository"), ownerID: OfficialCatalog.ownerID,
                                         repositoryID: repositoryID, version: version, digest: digest))
    }
}

extension ComponentDistribution {
    static let oauthURL = "https://registry.aides.dev/oauth/v1/index.json"

    func refreshOAuth(_ service: AidesService, scope: OperationScope) async -> OAuthDelivery.Refresh {
        let state = await service.store.snapshot()
        guard !Task.isCancelled, state.workspaceID == scope.workspace else { return .rejected }
        let bytes: Data
        do {
            if let device = scope.device { try state.requirePairedDevice(device) }
            bytes = try await fetch(Self.oauthURL)
        } catch {
            state.oauthDelivery.failed(.offline)
            return .offline
        }
        do {
            try await service.store.acceptOAuthSnapshot(bytes, keys: keys, workspace: scope.workspace, device: scope.device)
            return .accepted
        } catch {
            state.oauthDelivery.failed(.rejected)
            return .rejected
        }
    }
}
