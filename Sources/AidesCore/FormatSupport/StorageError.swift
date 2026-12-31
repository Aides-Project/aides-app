import Foundation

public struct StorageError: Error, LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}
