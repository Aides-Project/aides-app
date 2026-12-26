import AidesCore
import Foundation
@testable import AidesServer

/// Isolated website replay for the store and authenticated HTTP tests.
/// Exact paths only. Never follow a network redirect or consult a live origin.
actor CenterReplay {
    private let root: URL
    private var disabled = false
    private var beforeWebP: (@Sendable () async throws -> Void)?
    private(set) var images = 0

    init(root: URL) { self.root = root.resolvingSymlinksInPath() }

    func disableWebP() { disabled = true }
    func interceptNextWebP(_ action: @escaping @Sendable () async throws -> Void) { beforeWebP = action }

    func get(_ url: URL, limit: Int) async throws -> ServiceResponse {
        let path = url.path
        guard url.absoluteString == "https://aides.dev" + path else { throw URLError(.badURL) }
        let mime: String
        if path.wholeMatch(of: #/\/component-center/v1/assets/[0-9a-f]{64}\.png/#) != nil {
            mime = "image/png"
        } else if path.wholeMatch(of: #/\/component-artwork/v1/assets/[0-9a-f]{64}\.webp/#) != nil {
            mime = "image/webp"
        } else if path == "/component-artwork/v1/index.json" ||
                    path.wholeMatch(of: #/\/component-center/v1/((en|zh)/index|details/[0-9a-f]{64})\.json/#) != nil {
            mime = "application/json"
        } else { throw URLError(.badURL) }
        let file = root.appending(path:path).resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/") else { throw URLError(.badURL) }
        var data = try Data(contentsOf:file)
        guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        if disabled && path == "/component-artwork/v1/index.json" {
            var current = try JSONDecoder().decode([String:CJ].self,from:data)
            current["entries"] = .array([])
            data = try JSONEncoder().encode(current)
        }
        if mime.hasPrefix("image/") { images += 1 }
        if mime == "image/webp", let action = beforeWebP {
            beforeWebP = nil
            try await action()
        }
        return ServiceResponse(status:200,headers:["content-type":mime],body:data)
    }
}
