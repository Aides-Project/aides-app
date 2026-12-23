import AidesCore
import Foundation

enum SystemHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        if request.action == "sample" { return try await SystemSamplingHost.execute(request) }
        if request.action == "ocr" {
            guard let server = Bundle.main.executableURL else { throw ComponentAdapterError.unavailable }
            #if DEBUG
            if let directory = FormatHost.testDirectory {
                return try await OCRHost.execute(request, directory: directory)
            }
            #endif
            let directory = server.resolvingSymlinksInPath().deletingLastPathComponent()
            return try await OCRHost.execute(request, directory: directory)
        }
        throw ComponentAdapterError.unavailable
    }
}
