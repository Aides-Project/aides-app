import AidesCore
import Foundation

/// Trusted adapters opt in individually. No component receives a handle or
/// bytes from another installation. The gateway owns the authorization closure.
protocol FileCopyService: ServiceAdapter {
    static func copyFile(_ operation: FileCopyOperation, at location: ResolvedFileLocation,
                         authorize: @Sendable (CJ) async throws -> ServiceSession) async throws -> FileCopyResult
}

// Dropbox opts in only through its separate, create-only transfer path.
extension EcoN09: FileCopyService {}

enum FileCopyOperation: Sendable {
    case inspect(name: String)
    case read
    case create(name: String, version: String, bytes: Data)
}

enum FileCopyResult: Sendable {
    case folder(version: String)
    case content(Data)
    case verified(digest: String)
}
