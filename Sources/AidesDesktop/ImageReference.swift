import CoreGraphics
import CryptoKit
import Foundation

enum ImagePolicy: String, Sendable, Hashable {
    /// Session memory and the authorized source only. Never consult local files.
    case memoryOnly
    /// Read-only application resources. Never fetch or persist.
    case bundleOnly
    /// Verified public content may use disk, bundle and the authorized source.
    case publicCache
}

enum ImageFormat: String, Sendable, Hashable {
    case png, webp
}

/// A candidate from an adapter, never a locator or an authorization grant.
/// Use the whole value for in-flight requests. Rotate scope on every change of
/// host, account, workspace, permission or other access boundary.
struct ImageReference: Hashable, Sendable {
    let source: String
    let scope: UUID
    let resource: String
    let kind: String
    let original: String
    let digest: String
    let format: ImageFormat
    let bytes, width, height, scale: Int
    let variant: String
    let policy: ImagePolicy
    let expiresAt: Date?

    /// For verified bytes and decoded pixels only, after checking current access.
    let cacheKey: String

    init?(source: String, scope: UUID, resource: String, kind: String, original: String, digest: String,
          format: ImageFormat, bytes: Int, width: Int, height: Int, scale: Int, variant: String = "final",
          policy: ImagePolicy = .memoryOnly, expiresAt: Date? = nil) {
        // Global ceilings. Each adapter must enforce its own narrower format limits.
        guard (1...8 * 1024 * 1024).contains(bytes), (1...4).contains(scale),
              (1...4096).contains(width), (1...4096).contains(height), width * height <= 4 * 1024 * 1024,
              expiresAt?.timeIntervalSinceReferenceDate.isFinite != false,
              [source, resource, kind, variant].allSatisfy(Self.validToken),
              Self.validDigest(original), original == digest || Self.validDigest(digest)
        else { return nil }
        self.source = source
        self.scope = scope
        self.resource = resource
        self.kind = kind
        self.original = original
        self.digest = digest
        self.format = format
        self.bytes = bytes
        self.width = width
        self.height = height
        self.scale = scale
        self.variant = variant
        self.policy = policy
        self.expiresAt = expiresAt

        // Tokens cannot contain the separator. Public pixels survive account and
        // language switches, but never cross source, policy or rendition boundaries.
        var fields = ["v1", source, kind, original, digest, format.rawValue, String(bytes), String(width),
                      String(height), String(scale), variant, policy.rawValue]
        if policy == .memoryOnly {
            fields += [scope.uuidString, resource, expiresAt.map { String($0.timeIntervalSinceReferenceDate) } ?? ""]
        }
        cacheKey = Self.sha256(Data(fields.joined(separator: "|").utf8))
    }

    var isCurrent: Bool { expiresAt.map { $0 > Date() } ?? true }

    func matches(_ data: Data) -> Bool {
        data.count == bytes && Self.sha256(data) == digest
    }

    // Check bounded ASCII directly. A single launch can prepare hundreds of candidates.
    private static func validToken(_ token: String) -> Bool {
        func alphanumeric(_ c: UInt8) -> Bool {
            (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
        }
        guard token.utf8.count <= 128, let first = token.utf8.first, alphanumeric(first) else { return false }
        return token.utf8.allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 } // - . _
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func sha256(_ data: Data) -> String {
        let hex = Array("0123456789abcdef".utf8)
        var result = [UInt8]()
        result.reserveCapacity(64)
        for byte in SHA256.hash(data: data) {
            result.append(hex[Int(byte >> 4)])
            result.append(hex[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
    }
}

@MainActor
protocol ImageSource: AnyObject, Sendable {
    /// Check the entire candidate against the current authorized set. On
    /// revocation withdraw the candidates and invalidate their pipeline scope.
    func allows(_ reference: ImageReference) -> Bool

    /// Resolve only immutable files in the application resources, never an external path.
    nonisolated func bundledImage(for reference: ImageReference) -> URL?

    /// Fetch only the named candidate through the adapter's authenticated transport.
    func fetch(_ reference: ImageReference) async -> Data?

    /// A fetched payload failed verification or decode. Never called for
    /// local misses, cancelled work or a revoked candidate.
    func rejectedDownload(_ reference: ImageReference)

    /// Strict format, size and single-frame validation and complete decode, off main.
    nonisolated func decode(_ data: Data, for reference: ImageReference) -> CGImage?
}

extension ImageSource {
    /// Use before cache lookups, after suspension, before storing and at display.
    func permits(_ reference: ImageReference) -> Bool {
        reference.isCurrent && allows(reference)
    }

    nonisolated func bundledImage(for reference: ImageReference) -> URL? { nil }
    func fetch(_ reference: ImageReference) async -> Data? { nil }
    func rejectedDownload(_ reference: ImageReference) {}
}
