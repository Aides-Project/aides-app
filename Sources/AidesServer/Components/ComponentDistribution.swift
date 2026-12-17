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
    /// Only a community asset download can redirect to GitHub's CDN.
    /// The official registry and repository metadata must be direct responses.
    static func allowsRedirect(from source: URL, to target: URL) -> Bool {
        let allowed = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
        return source.scheme == "https" && source.host == "github.com" &&
            target.scheme == "https" && allowed.contains(target.host ?? "") &&
            target.user == nil && target.password == nil && target.port == nil
    }

    var keys = OfficialCatalog.trustedKeys
    var fetch: @Sendable (String) async throws -> Data = { path in
        guard let url = URL(string:path) else { throw StorageError("Invalid release location.") }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration:config,delegate:ReleaseSession(),delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        let (stream,response) = try await session.bytes(from:url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= 5_242_880,
              url.host != "registry.aides.dev" || response.url == url else {
            throw StorageError("Release unavailable.")
        }
        var result = Data()
        for try await byte in stream {
            guard result.count < 5_242_880 else { throw StorageError("Release too large.") }
            result.append(byte)
        }
        return result
    }

    /// All path components derive from the verified catalog. No caller-supplied URL.
    func download(_ item: CJ) async throws -> (LocalImport, ComponentOrigin) {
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
        try CatalogDeclarations.verify(item, package: package)
        return (package, ComponentOrigin(repository: try item.field("repository"), ownerID: OfficialCatalog.ownerID,
                                         repositoryID: repositoryID, version: version, digest: digest))
    }

    /// GitHub Release assets remain an independent delivery channel for community sources.
    func communityRelease(_ request:CJ) async throws -> (LocalImport,ComponentOrigin) {
        let name = try request.field("repository")
        let bad = StorageError("Could not verify repository, tag or release asset.")
        guard name.wholeMatch(of:/[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*/) != nil else { throw bad }
        let official = StorageError("Choose this component from the signed official catalog.")
        guard !name.lowercased().hasPrefix("aides-project/") else { throw official }
        let base = "https://api.github.com/repos/"+name
        let repo = try JSONDecoder().decode(CJ.self,from:await fetch(base))
        guard repo["full_name"]?.text.lowercased() == name.lowercased(), let owner = repo["owner"]?["id"]?.intValue,
              let id = repo["id"]?.intValue, id > 0, owner > 0 else { throw bad }
        guard owner != OfficialCatalog.ownerID else { throw official }
        var target = "latest"
        if let version = request["version"]?.stringValue {
            _ = try PackageContract.version(version)
            target = "tags/v"+version
        }
        let release = try JSONDecoder().decode(CJ.self,from:await fetch(base+"/releases/"+target))
        let tag = try release.field("tag_name")
        let version = String(tag.dropFirst())
        _ = try PackageContract.version(version)
        guard tag.hasPrefix("v"), request["version"] == nil || request["version"]?.text == version,
              release["draft"]?.boolValue == false, release["prerelease"]?.boolValue == false,
              let assets = release["assets"]?.arrayValue else { throw bad }
        let zip = assets.filter { $0["name"]?.text.hasSuffix("-"+version+".zip") == true }
        guard zip.count == 1, let file = zip.first, let filename = file["name"]?.stringValue,
              ComponentArchive.valid(filename), !filename.contains("/") else { throw bad }
        let prefix = "https://github.com/"+(try repo.field("full_name"))+"/releases/download/"+tag+"/"
        let sidecars = assets.filter { $0["name"] == .string(filename+".sha256") }
        guard file["browser_download_url"]?.text == prefix+filename,
              sidecars.count == 1, let sidecar = sidecars.first,
              sidecar["browser_download_url"] == .string(prefix+filename+".sha256")
        else { throw bad }
        let data = try await fetch(prefix+filename)
        let digest = LocalImport.digest(data)
        let checksum = try await fetch(prefix+filename+".sha256")
        guard String(decoding:checksum,as:UTF8.self).split(whereSeparator:\.isWhitespace).first == Substring(digest),
              file["digest"] == nil || file["digest"] == .string("sha256:"+digest),
              sidecar["digest"] == nil || sidecar["digest"] == .string("sha256:"+LocalImport.digest(checksum)),
              request["expectedDigest"] == nil || request["expectedDigest"]?.text == digest
        else { throw bad }
        let package = try ComponentArchive.unpack(data)
        let (m,_) = try PackageContract(files:package.files).validate()
        guard filename == m.id+"-"+m.version+".zip", version == m.version else { throw bad }
        return (package,ComponentOrigin(repository:name,ownerID:owner,repositoryID:id,version:version,digest:digest))
    }
}
