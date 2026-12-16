import AidesCore
import Foundation

private final class ReleaseSession: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allowed = ["github.com","release-assets.githubusercontent.com","objects.githubusercontent.com"]
        completionHandler(request.url?.scheme == "https" && allowed.contains(request.url?.host ?? "") ? request : nil)
    }
}

struct ComponentDistribution: Sendable {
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
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= 5_242_880 else {
            throw StorageError("Release unavailable.")
        }
        var result = Data()
        for try await byte in stream {
            guard result.count < 5_242_880 else { throw StorageError("Release too large.") }
            result.append(byte)
        }
        return result
    }

    func release(_ request:CJ) async throws -> (LocalImport,ComponentOrigin) {
        let name = try request.field("repository")
        let bad = StorageError("Could not verify repository, tag or release asset.")
        guard name.wholeMatch(of:/[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*/) != nil else { throw bad }
        let base = "https://api.github.com/repos/"+name
        let repo = try JSONDecoder().decode(CJ.self,from:await fetch(base))
        guard repo["full_name"]?.text.lowercased() == name.lowercased(), let owner = repo["owner"]?["id"]?.intValue,
              let id = repo["id"]?.intValue else { throw bad }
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
        guard file["browser_download_url"]?.text == prefix+filename,
              assets.contains(where:{ $0["name"]?.text == filename+".sha256" && $0["browser_download_url"]?.text == prefix+filename+".sha256" })
        else { throw bad }
        let data = try await fetch(prefix+filename)
        let digest = LocalImport.digest(data)
        let checksum = try await fetch(prefix+filename+".sha256")
        guard String(decoding:checksum,as:UTF8.self).split(whereSeparator:\.isWhitespace).first == Substring(digest),
              file["digest"] == nil || file["digest"] == .string("sha256:"+digest),
              request["expectedDigest"] == nil || request["expectedDigest"]?.text == digest,
              request["digest"] == nil || (request["digest"]?.text == digest && owner == 368857922)
        else { throw bad }
        let package = try ComponentArchive.unpack(data)
        let (m,_) = try PackageContract(files:package.files).validate()
        guard filename == m.id+"-"+m.version+".zip", version == m.version else { throw bad }
        return (package,ComponentOrigin(repository:name,ownerID:owner,repositoryID:id,version:version,digest:digest))
    }
}
