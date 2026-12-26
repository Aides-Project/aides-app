import AidesCore
import Foundation

/// Only the native Photos adapter resolves a reviewed local reference to a remote
/// ID. Bind that mutation to the selected album, never the whole asset library.
enum ImmichWrite {
    static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: /[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}/) != nil
    }

    static func membership(_ path: [String]) -> Bool {
        path.count == 4 && path[0] == "api" && path[1] == "albums" && validID(path[2]) && path[3] == "assets"
    }

    static func authorize(_ command: ServiceCommand, route: ServiceRoute, caller: String,
                          selector: String?, path: [String]) throws {
        let denied = ComponentAdapterError.denied
        guard route.profile == "immich", case .bound = route.endpoint, caller == "view",
              route.methods == ["token"], route.scopes.contains("albums.read"),
              let roots = selector?.components(separatedBy: "/"), (2...3).contains(roots.count),
              roots.allSatisfy(validID), roots.count == 2 || roots[1] != roots[2] else { throw denied }
        switch (command, route.operation, route.action) {
        case (.immichUpload, "upload", "create"):
            guard route.scopes.contains("assets.upload") else { throw denied }
        case (.post, "create", "create"):
            guard route.scopes.contains("albums.create") else { throw denied }
        case (.immichRemove, "remove", "update"):
            guard route.scopes.contains("albums.remove"), membership(path), path[2] == roots[1] else { throw denied }
        case (.replace, "add", "update"):
            guard route.scopes.contains("albums.add"), roots.count == 3, membership(path), path[2] == roots[2]
            else { throw denied }
        default: throw denied
        }
    }

    /// The adapter supplies a sanitized copy. Use only the copy's creation time
    /// and a fresh compatibility ID, never the user's device, filename or path.
    static func upload(_ data: Data) throws -> ServicePlan {
        guard data.starts(with: [255, 216, 255]), data.suffix(2).elementsEqual([255, 217]),
              ArtifactFormat.jpeg.accepts(data) else { throw ComponentAdapterError.denied }
        let boundary = "Aides-" + UUID().uuidString
        let timestamp = Date.now.ISO8601Format()
        var body = Data()
        for (field, value) in [("deviceId", "Aides"), ("deviceAssetId", UUID().uuidString),
                               ("fileCreatedAt", timestamp), ("fileModifiedAt", timestamp)] {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"assetData\"; filename=\"photo.jpg\"\r\n".utf8))
        body.append(Data("Content-Type: image/jpeg\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return ServicePlan(method: "POST", headers: ["content-type": "multipart/form-data; boundary=" + boundary],
                           body: body, mutating: true)
    }
}
