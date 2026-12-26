// Build only the runtime's image validators, without bootstrapping SwiftPM or
// reading any catalog or workspace. StorageError normally lives in AidesCore.
import CryptoKit
import Foundation

struct StorageError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

@main
enum CheckSeedImages {
    struct File: Decodable {
        let path: String
        let width: Int
        let height: Int
        let bytes: Int
        let sha256: String
    }

    static func main() throws {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        for file in try JSONDecoder().decode([File].self, from: input) {
            do {
                try autoreleasepool {
                    let data = try Data(contentsOf: URL(fileURLWithPath: file.path))
                    guard data.count == file.bytes,
                          SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == file.sha256
                    else { throw StorageError("Image changed during validation") }
                    if file.path.hasSuffix(".png") {
                        _ = try CenterArtwork.checkPNG(data, width: file.width, height: file.height)
                    } else {
                        _ = try CenterArtwork.checkWebP(data, width: file.width, height: file.height)
                    }
                }
            } catch {
                FileHandle.standardError.write(Data("Invalid seed image \(file.sha256)\n".utf8))
                exit(1)
            }
        }
    }
}
