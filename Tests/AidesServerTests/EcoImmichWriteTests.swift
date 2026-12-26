import AidesCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AidesServer

struct EcoImmichWriteTests {
    private let user = "ffc0559d-7272-4276-a341-48e707312382"
    private let album = "230a348e-27bc-42be-baaf-238ca220f11b"
    private let asset = "af629f4e-c9b6-4202-93ec-d0f5cb8399f5"
    private let upload = ["api", "assets"]
    private var membership: [String] { ["api", "albums", album, "assets"] }

    private func plan(_ command: ServiceCommand, _ path: [String], _ action: String,
                      profile: String = "immich", headers: [String: String] = [:]) throws -> ServicePlan {
        let site = try ServiceEndpoint(bound: "https://photos.test:8443/site", privateNetwork: true)
        return try command.prepare(on: site, path: path, action: action, headers: headers, profile: profile)
    }

    private func jpeg() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let image = try #require(context.makeImage())
        let bytes = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, nil)
        try #require(CGImageDestinationFinalize(target))
        return bytes as Data
    }

    @Test func multipartContainsOnlyOnePhotoAndFixedFields() throws {
        let jpeg = try jpeg()
        let request = try plan(.immichUpload(data: jpeg), upload, "create")
        #expect(request.mutating && request.method == "POST")
        let header = try #require(request.headers["content-type"])
        let prefix = "multipart/form-data; boundary="
        #expect(header.hasPrefix(prefix) && request.headers.count == 1)
        let boundary = String(header.dropFirst(prefix.count))
        #expect(!boundary.isEmpty && boundary.count <= 70)
        let body = try #require(request.body)
        let range = try #require(body.range(of: jpeg))
        let text = String(decoding: body[..<range.lowerBound], as: UTF8.self)
        let parts = text.components(separatedBy: "--\(boundary)\r\n")
        try #require(parts.count == 6 && parts[0].isEmpty)
        var fields = [String: String]()
        for part in parts[1...4] {
            let elements = part.components(separatedBy: "\"")
            try #require(elements.count == 3 && elements[0] == "Content-Disposition: form-data; name=")
            // CRLF is one Swift Character but two bytes on the wire.
            let bytes = elements[2].utf8
            let opening = "\r\n\r\n".utf8
            let closing = "\r\n".utf8
            try #require(bytes.starts(with: opening) && bytes.suffix(closing.count).elementsEqual(closing))
            let value = bytes.dropFirst(opening.count).dropLast(closing.count)
            fields[elements[1]] = String(decoding: value, as: UTF8.self)
        }
        #expect(fields["deviceId"] == "Aides")
        #expect(UUID(uuidString: fields["deviceAssetId"] ?? "") != nil)
        let stamp = try #require(fields["fileCreatedAt"])
        #expect(stamp.hasSuffix("Z") && ISO8601DateFormatter().date(from: stamp) != nil)
        #expect(fields["fileModifiedAt"] == stamp)
        #expect(parts[5] == "Content-Disposition: form-data; name=\"assetData\"; filename=\"photo.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n")
        #expect(body[range.upperBound...] == Data("\r\n--\(boundary)--\r\n".utf8))
    }

    @Test func removalIsOneMembershipUpdateWithLength() throws {
        let request = try plan(.immichRemove(id: asset), membership, "update")
        #expect(request.mutating && request.method == "DELETE")
        #expect(request.headers == ["content-type": "application/json"])
        let bytes = try #require(request.body)
        #expect(bytes == Data("{\"ids\":[\"\(asset)\"]}".utf8))
        let site = try ServiceEndpoint(bound: "https://photos.test:8443/site", privateNetwork: true)
        let url = try site.url(segments: membership)
        #expect(url.absoluteString == "https://photos.test:8443/site/api/albums/\(album)/assets")
        let headers = try ServiceTransport.fields(site, url: url, method: request.method,
                                                  headers: request.headers, size: bytes.count)
        #expect(headers.first(name: "Content-Length") == String(bytes.count))
        let add = ServiceCommand.replace(.object(["ids": .array([.string(asset)])]))
        #expect(try plan(add, membership, "update").method == "PUT")
        let create = ServiceCommand.post(.object(["albumName": .string("冬日")]))
        #expect(try plan(create, ["api", "albums"], "create").method == "POST")
    }

    @Test func cannotDeleteOriginalOrInjectAnotherWrite() throws {
        let remove = ServiceCommand.immichRemove(id: asset)
        for path in [upload, upload + [asset], ["api", "albums", album], membership + [asset], ["api", "trash"]] {
            #expect(throws: ComponentAdapterError.denied) { try plan(remove, path, "update") }
            #expect(throws: ComponentAdapterError.denied) { try plan(.delete, path, "delete") }
            #expect(throws: ComponentAdapterError.denied) { try plan(.replace(.object([:])), path, "update") }
            #expect(throws: ComponentAdapterError.denied) { try plan(.post(.object([:])), path, "create") }
        }
        for bad in ["", asset.uppercased(), asset + "/..", asset + "?force=true", String(asset.dropLast()),
                    "af629f4e-c9b6-1202-93ec-d0f5cb8399f5"] {
            #expect(throws: ComponentAdapterError.denied) { try plan(.immichRemove(id: bad), membership, "update") }
            #expect(throws: ComponentAdapterError.denied) { try plan(remove, ["api", "albums", bad, "assets"], "update") }
        }
        let multi = ServiceCommand.replace(.object(["ids": .array([.string(asset), .string(album)])]))
        #expect(throws: ComponentAdapterError.denied) { try plan(multi, membership, "update") }
        let alternate = ServiceCommand.post(.object(["albumName": .string("x"), "assetIds": .array([.string(asset)])]))
        #expect(throws: ComponentAdapterError.denied) { try plan(alternate, ["api", "albums"], "create") }
    }

    @Test func rejectsWrongProfileActionHeadersAndInvalidJPEG() throws {
        let jpeg = try jpeg()
        let send = ServiceCommand.immichUpload(data: jpeg)
        let remove = ServiceCommand.immichRemove(id: asset)
        for (command, path, action) in [(send, upload, "create"), (remove, membership, "update")] {
            #expect(throws: ComponentAdapterError.denied) { try plan(command, path, action, profile: "paperless") }
            for wrong in ["read", "create", "update", "delete", "send"] where wrong != action {
                #expect(throws: ComponentAdapterError.denied) { try plan(command, path, wrong) }
            }
            for name in ["X-HTTP-Method-Override", "Accept", "If-Match", "Content-Type"] {
                #expect(throws: ComponentAdapterError.denied) { try plan(command, path, action, headers: [name: "\"x\""]) }
            }
        }
        #expect(throws: ComponentAdapterError.denied) { try plan(send, membership, "create") }
        for bad in [Data(), Data([255, 216, 255, 217]), jpeg + Data([0]), Data(jpeg.dropLast()),
                    jpeg.prefix(3) + Data(repeating: 0, count: 8 << 20) + jpeg.suffix(2)] {
            #expect(throws: ComponentAdapterError.denied) { try plan(.immichUpload(data: bad), upload, "create") }
        }
    }

    @Test func bindsMutationToViewScopeOperationAndSelectedAlbum() throws {
        let destination = "f3f2993b-1ee6-4d4e-a48a-038cc614d92b"
        let target = ["api", "albums", destination, "assets"]
        let selector = [user, album, destination].joined(separator: "/")
        let remove = ServiceCommand.immichRemove(id: asset)
        let add = ServiceCommand.replace(.object(["ids": .array([.string(asset)])]))
        let send = ServiceCommand.immichUpload(data: try jpeg())
        func check(_ command: ServiceCommand, _ path: [String], _ operation: String, _ scope: String,
                   caller: String = "view", endpoint: ServiceRoute.Endpoint = .bound, root: String? = nil) throws {
            let route = ServiceRoute(profile: "immich", operation: operation, action: operation == "upload" ? "create" : "update",
                                     origin: "https://immich.invalid", endpoint: endpoint, methods: ["token"],
                                     scopes: ["albums.read", scope], callers: ["view"], inputs: ["resource"], uses: [.display])
            try ImmichWrite.authorize(command, route: route, caller: caller, selector: root ?? selector, path: path)
        }
        try check(remove, membership, "remove", "albums.remove")
        try check(add, target, "add", "albums.add")
        try check(send, upload, "upload", "assets.upload")
        for (command, path, operation, scope) in [(remove, membership, "remove", "albums.remove"),
                                                  (add, target, "add", "albums.add"), (send, upload, "upload", "assets.upload")] {
            #expect(throws: ComponentAdapterError.denied) { try check(command, path, operation, scope, caller: "agent") }
            #expect(throws: ComponentAdapterError.denied) { try check(command, path, operation, "other") }
            #expect(throws: ComponentAdapterError.denied) { try check(command, path, "browse", scope) }
            #expect(throws: ComponentAdapterError.denied) { try check(command, path, operation, scope, root: album) }
            #expect(throws: ComponentAdapterError.denied) {
                try check(command, path, operation, scope, endpoint: .official("https://photos.test"))
            }
        }
        #expect(throws: ComponentAdapterError.denied) { try check(remove, target, "remove", "albums.remove") }
        #expect(throws: ComponentAdapterError.denied) { try check(add, membership, "add", "albums.add") }
        #expect(throws: ComponentAdapterError.denied) { try check(add, target, "add", "albums.add", root: user + "/" + album) }
    }

    @Test func deletionCredentialNeverReachesTheLibrary() throws {
        func check(_ profile: String, _ path: [String], query: Bool = false, slash: Bool = false) throws {
            let source = try #require(ComponentServiceSource.source(profile))
            var fields: [String: CJ] = ["entry": .string(profile), "declaration": .string(profile),
                "origin": .string(source.origin), "method": .string(source.method), "name": .string("Fixture"),
                "subject": .string(user), "privateNetwork": .bool(false), "permissions": .array([.string("read")]),
                "endpoint": .string("https://photos.test:8443/site")]
            for key in ["id", "installation", "owner", "generation", "workspace"] { fields[key] = .id(UUID()) }
            let account = try HostAccount.decode(.object(fields))
            let endpoint = try ServiceEndpoint.selfHosted(account)
            var url = try endpoint.url(segments: path, query: query ? [.init(name: "force", value: "true")] : [],
                                       trailingSlash: slash)
            var headers = [String: String]()
            try ServiceCredentials.apply("fixture", account: account, endpoint: endpoint, url: &url,
                                         headers: &headers, method: "DELETE")
            if profile == "immich" { #expect(headers == ["X-Api-Key": "fixture"]) }
            else { #expect(headers == ["Authorization": "Token fixture"]) }
        }
        try check("immich", membership)
        try check("paperless", ["api", "documents", "123"], slash: true)
        #expect(throws: ComponentAdapterError.denied) { try check("immich", membership, query: true) }
        #expect(throws: ComponentAdapterError.denied) { try check("immich", membership, slash: true) }
        for path in [upload, upload + [asset], ["api", "albums", album], ["api", "albums", "any", "assets"]] {
            #expect(throws: ComponentAdapterError.denied) { try check("immich", path) }
        }
    }
}
