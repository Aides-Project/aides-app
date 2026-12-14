import CryptoKit
import Foundation
import Synchronization

enum LocalModelDownloadError: LocalizedError {
    case unverifiedFile
    case invalidConfiguration
    case networkFailure
    case insufficientSpace

    var errorDescription: String? {
        switch self {
        case .unverifiedFile: "A downloaded model file failed verification."
        case .invalidConfiguration: "The model configuration does not match the supported catalog entry."
        case .networkFailure: "Could not download the model from Hugging Face. Try again."
        case .insufficientSpace: "There is not enough free space on the server for this model."
        }
    }
}

enum LocalModelDownload {
    typealias Transfer = @Sendable (URL, LocalModelFile, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void

    static func stage(
        _ artifact: LocalModelArtifact, in directory: URL,
        using transfer: Transfer, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        if let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, capacity < artifact.variant.sizeBytes {
            throw LocalModelDownloadError.insufficientSpace
        }
        var completed: Int64 = 0
        for file in artifact.files {
            try Task.checkCancellation()
            let destination = directory.appending(path: file.name)
            let base = completed
            try await transfer(artifact.source(for: file), file, destination) { progress(base + $0) }
            try verify(file, at: destination)
            completed += file.bytes
            progress(completed)
        }
        try verifyConfiguration(artifact, in: directory)
        try Data(artifact.revision.utf8).write(to: directory.appending(path: ".aides-ready"), options: .atomic)
    }

    static func isComplete(_ artifact: LocalModelArtifact, in directory: URL) -> Bool {
        let marker = directory.appending(path: ".aides-ready")
        guard let properties = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              properties.isDirectory == true, properties.isSymbolicLink == false,
              let attributes = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              attributes.fileSize == artifact.revision.utf8.count,
              (try? String(contentsOf: marker, encoding: .utf8)) == artifact.revision,
              artifact.files.allSatisfy({ hasExpectedSize($0, at: directory.appending(path: $0.name)) })
        else { return false }
        return (try? verifyConfiguration(artifact, in: directory)) != nil
    }

    static func fetch(
        _ source: URL, _ file: LocalModelFile, _ destination: URL, _ progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let delegate = ModelTransferDelegate(file: file, destination: destination, progress: progress)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: source)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.connect(continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            if error.code == .cannotWriteToFile { throw LocalModelDownloadError.insufficientSpace }
            throw LocalModelDownloadError.networkFailure
        }
    }

    fileprivate static func hasExpectedSize(_ file: LocalModelFile, at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false, let length = values.fileSize
        else { return false }
        return Int64(length) == file.bytes
    }

    static func verifyReviewer(_ artifact: LocalModelArtifact, in directory: URL) throws {
        let expected = Set(artifact.files.map(\.name)).union([".aides-ready"])
        guard Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)) == expected else {
            throw LocalModelDownloadError.unverifiedFile
        }
        for file in artifact.files {
            try Task.checkCancellation()
            try verify(file, at: directory.appending(path: file.name))
        }
    }

    private static func verify(_ file: LocalModelFile, at url: URL) throws {
        guard hasExpectedSize(file, at: url) else { throw LocalModelDownloadError.unverifiedFile }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let digest: String
        if file.digest.count == 64 {
            var hash = SHA256()
            try hashFile(handle) { hash.update(data: $0) }
            digest = hexadecimal(hash.finalize())
        } else {
            // Hugging Face exposes the Git blob ID for files outside LFS.
            var hash = Insecure.SHA1()
            hash.update(data: Data("blob \(file.bytes)\0".utf8))
            try hashFile(handle) { hash.update(data: $0) }
            digest = hexadecimal(hash.finalize())
        }
        guard digest == file.digest else { throw LocalModelDownloadError.unverifiedFile }
    }

    private static func hashFile(_ handle: FileHandle, update: (Data) -> Void) throws {
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            update(chunk)
        }
    }

    private static func hexadecimal(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func verifyConfiguration(_ artifact: LocalModelArtifact, in directory: URL) throws {
        let url = directory.appending(path: "config.json")
        guard let configuration = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              configuration["model_type"] as? String == artifact.architecture,
              let quantization = configuration["quantization"] as? [String: Any],
              quantization["bits"] as? Int == artifact.quantizationBits,
              (configuration["vision_config"] is [String: Any]) == artifact.variant.acceptsImages,
              !artifact.variant.acceptsImages || configuration["language_model_only"] as? Bool != true
        else { throw LocalModelDownloadError.invalidConfiguration }
    }
}

private final class ModelTransferDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private enum TransferCompletion {
        case pending
        case waiting(CheckedContinuation<Void, any Error>)
        case finished(Result<Void, any Error>)
    }

    let file: LocalModelFile
    let destination: URL
    let progress: @Sendable (Int64) -> Void
    private let completion = Mutex(TransferCompletion.pending)
    private let nextReport = Mutex(ContinuousClock.now)

    init(file: LocalModelFile, destination: URL, progress: @escaping @Sendable (Int64) -> Void) {
        self.file = file
        self.destination = destination
        self.progress = progress
    }

    func connect(_ continuation: CheckedContinuation<Void, any Error>) {
        let previous = completion.withLock { state -> Result<Void, any Error>? in
            if case .finished(let result) = state { return result }
            state = .waiting(continuation)
            return nil
        }
        if let previous { continuation.resume(with: previous) }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host?.lowercased(),
              host == "huggingface.co" || host == "cas-bridge.xethub.hf.co" ||
                host == "cdn-lfs.huggingface.co" || host.hasSuffix(".hf.co")
        else { completionHandler(nil); return }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > file.bytes || totalBytesExpectedToWrite > file.bytes {
            downloadTask.cancel()
        } else if nextReport.withLock({ next in
            let now = ContinuousClock.now
            guard now >= next else { return false }
            next = now + .milliseconds(150)
            return true
        }) {
            progress(totalBytesWritten)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        finish(Result {
            guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
                throw LocalModelDownloadError.networkFailure
            }
            guard LocalModelDownload.hasExpectedSize(file, at: location) else { throw LocalModelDownloadError.unverifiedFile }
            try FileManager.default.moveItem(at: location, to: destination)
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error { finish(.failure(error)) }
    }

    private func finish(_ result: Result<Void, any Error>) {
        let waiter = completion.withLock { state -> CheckedContinuation<Void, any Error>? in
            switch state {
            case .finished:
                return nil
            case .pending:
                state = .finished(result)
                return nil
            case .waiting(let continuation):
                state = .finished(result)
                return continuation
            }
        }
        waiter?.resume(with: result)
    }
}
