import AidesCore
import Foundation

private final class ReleaseSession: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        if task.originalRequest?.url?.host == "registry.aides.dev" {
            completionHandler(nil)
            return
        }
        let allowed = ["github.com","release-assets.githubusercontent.com","objects.githubusercontent.com"]
        completionHandler(request.url?.scheme == "https" && allowed.contains(request.url?.host ?? "") ? request : nil)
    }
}

struct ComponentDistribution: Sendable {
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

    /// Catalog installs bind the reviewed entry to a fresh, independently fetched
    /// official snapshot. Direct GitHub installs and updates never use the index.
    private func selectedEntry(_ request: CJ, repository: String) async throws -> CJ? {
        guard request["catalogEntry"] != nil || request["digest"] != nil else { return nil }
        let bad = StorageError("The official catalog selection changed. Refresh the catalog.")
        guard let selected = request["catalogEntry"],
              let id = selected["id"]?.stringValue, PackageContract.validID(id),
              repository == "Aides-Project/comp-" + id, selected["repository"] == .string(repository),
              selected["ownerID"]?.intValue == 368857922,
              let repositoryID = selected["repositoryID"]?.intValue, repositoryID > 0,
              let version = request["version"]?.stringValue, selected["version"] == .string(version),
              version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
              selected["filename"] == .string(id+"-"+version+".zip"),
              let digest = request["digest"]?.stringValue, selected["digest"] == .string(digest),
              digest.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw bad }
        let bytes = try await fetch("https://raw.githubusercontent.com/Aides-Project/components/main/registry/index-v1.json")
        let index = try PackageJSON.decode(bytes,path:"index-v1.json")
        guard index["schemaVersion"] == .int(1),
              let matches = index["entries"]?.arrayValue?.filter({
                  $0["id"] == .string(id) || $0["repositoryID"]?.intValue == repositoryID || $0["repository"] == .string(repository)
              }), matches == [selected] else { throw bad }
        return selected
    }

    func release(_ request:CJ) async throws -> (LocalImport,ComponentOrigin) {
        let name = try request.field("repository")
        let bad = StorageError("Could not verify repository, tag or release asset.")
        guard name.wholeMatch(of:/[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*/) != nil else { throw bad }
        let selected = try await selectedEntry(request, repository:name)
        let base = "https://api.github.com/repos/"+name
        let repo = try JSONDecoder().decode(CJ.self,from:await fetch(base))
        guard repo["full_name"]?.text.lowercased() == name.lowercased(), let owner = repo["owner"]?["id"]?.intValue,
              let id = repo["id"]?.intValue, id > 0, owner > 0 else { throw bad }
        let official = owner == 368857922
        if official {
            guard repo["owner"]?["type"] == .string("Organization"), repo["private"] == .bool(false) else { throw bad }
        }
        if let selected {
            guard official, selected["repositoryID"]?.intValue == id, repo["full_name"] == selected["repository"] else { throw bad }
        }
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
              !official || release["immutable"] == .bool(true),
              release["draft"]?.boolValue == false, release["prerelease"]?.boolValue == false,
              let assets = release["assets"]?.arrayValue else { throw bad }
        let zip = assets.filter { $0["name"]?.text.hasSuffix("-"+version+".zip") == true }
        guard zip.count == 1, let file = zip.first, let filename = file["name"]?.stringValue,
              ComponentArchive.valid(filename), !filename.contains("/") else { throw bad }
        let prefix = "https://github.com/"+(try repo.field("full_name"))+"/releases/download/"+tag+"/"
        let sidecars = assets.filter { $0["name"] == .string(filename+".sha256") }
        guard file["browser_download_url"]?.text == prefix+filename,
              selected == nil || selected?["filename"] == .string(filename),
              sidecars.count == 1, let sidecar = sidecars.first,
              sidecar["browser_download_url"] == .string(prefix+filename+".sha256")
        else { throw bad }
        let data = try await fetch(prefix+filename)
        let digest = LocalImport.digest(data)
        let checksum = try await fetch(prefix+filename+".sha256")
        guard String(decoding:checksum,as:UTF8.self).split(whereSeparator:\.isWhitespace).first == Substring(digest),
              (!official && file["digest"] == nil) || file["digest"] == .string("sha256:"+digest),
              (!official && sidecar["digest"] == nil) || sidecar["digest"] == .string("sha256:"+LocalImport.digest(checksum)),
              !official || String(decoding:checksum,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) == digest+"  "+filename,
              request["expectedDigest"] == nil || request["expectedDigest"]?.text == digest,
              request["digest"] == nil || (request["digest"]?.text == digest && owner == 368857922)
        else { throw bad }
        let package = try ComponentArchive.unpack(data)
        let (m,_) = try PackageContract(files:package.files).validate()
        guard filename == m.id+"-"+m.version+".zip", version == m.version else { throw bad }
        if let selected {
            guard selected["id"] == .string(m.id), selected["name"] == .string(m.name),
                  selected["minAidesVersion"]?.stringValue == m.minAidesVersion else { throw bad }
        }
        return (package,ComponentOrigin(repository:name,ownerID:owner,repositoryID:id,version:version,digest:digest))
    }
}
