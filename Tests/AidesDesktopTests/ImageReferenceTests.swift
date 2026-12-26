import CoreGraphics
import Foundation
import Testing
@testable import AidesDesktop

/// A private thumbnail grant with no filesystem, server or component dependencies.
@MainActor
private final class ThumbnailGrant: ImageSource {
    var granted: ImageReference?

    func allows(_ reference: ImageReference) -> Bool { granted == reference }
    nonisolated func decode(_ data: Data, for reference: ImageReference) -> CGImage? { nil }
}

struct ImageReferenceTests {
    // SHA-256("abc")
    private let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    private let scope = UUID()

    private func thumbnail(source: String = "album", account: UUID? = nil, id: String = "photo-1",
                           kind: String = "thumbnail", original: String? = nil, digest: String? = nil,
                           format: ImageFormat = .png, bytes: Int = 3, width: Int = 32, height: Int = 32,
                           scale: Int = 1, variant: String = "final", policy: ImagePolicy = .memoryOnly,
                           expiry: Date? = nil) -> ImageReference? {
        ImageReference(source: source, scope: account ?? scope, resource: id, kind: kind, original: original ?? sha,
                       digest: digest ?? sha, format: format, bytes: bytes, width: width, height: height, scale: scale,
                       variant: variant, policy: policy, expiresAt: expiry)
    }

    @MainActor @Test func accessRequiresCurrentGrant() async throws {
        let adapter = ThumbnailGrant()
        let candidate = try #require(ImageReference(source: "album", scope: scope, resource: "photo-1", kind: "thumbnail",
                                                    original: sha, digest: sha, format: .png, bytes: 3,
                                                    width: 32, height: 32, scale: 1))
        #expect(candidate.policy == .memoryOnly)
        #expect(!adapter.permits(candidate))
        adapter.granted = candidate
        #expect(adapter.permits(candidate))
        #expect(adapter.bundledImage(for: candidate) == nil)
        #expect(await adapter.fetch(candidate) == nil)
        let differentUser = try #require(thumbnail(account: UUID()))
        #expect(!adapter.permits(differentUser))
        let promoted = try #require(thumbnail(policy: .publicCache))
        #expect(!adapter.permits(promoted))
        adapter.granted = nil
        #expect(!adapter.permits(candidate))
        let expired = try #require(thumbnail(expiry: .distantPast))
        adapter.granted = expired
        #expect(!adapter.permits(expired))
    }

    @Test func privateAndPublicPixelIdentities() throws {
        let privateImage = try #require(thumbnail())
        #expect(privateImage == thumbnail())
        for candidate in [thumbnail(account: UUID()), thumbnail(id: "other"), thumbnail(expiry: .distantFuture),
                          thumbnail(policy: .bundleOnly), thumbnail(policy: .publicCache)] {
            let other = try #require(candidate)
            #expect(other.cacheKey != privateImage.cacheKey)
        }
        let first = try #require(thumbnail(policy: .publicCache))
        let second = try #require(thumbnail(account: UUID(), id: "other", policy: .publicCache))
        #expect(first != second)
        #expect(first.cacheKey == second.cacheKey)
        #expect(first.cacheKey.wholeMatch(of: /[0-9a-f]{64}/) != nil)
        let other = String(repeating: "a", count: 64)
        for candidate in [thumbnail(source: "provider", policy: .publicCache), thumbnail(policy: .bundleOnly),
                          thumbnail(kind: "icon", policy: .publicCache), thumbnail(original: other, policy: .publicCache),
                          thumbnail(digest: other, policy: .publicCache), thumbnail(format: .webp, policy: .publicCache),
                          thumbnail(bytes: 4, policy: .publicCache), thumbnail(width: 16, policy: .publicCache),
                          thumbnail(height: 16, policy: .publicCache), thumbnail(scale: 2, policy: .publicCache),
                          thumbnail(variant: "preview", policy: .publicCache)] {
            let different = try #require(candidate)
            #expect(different.cacheKey != first.cacheKey)
        }
    }

    @Test func untrustedDescriptorsAndBytes() throws {
        let candidate = try #require(thumbnail())
        #expect(candidate.matches(Data("abc".utf8)))
        #expect(!candidate.matches(Data("ABC".utf8)))
        #expect(!candidate.matches(Data("abcd".utf8)))
        for bad in ["", "../file", "https://example.invalid", "/private", "a|b", "a\0b", String(repeating: "a", count: 129)] {
            #expect(thumbnail(source: bad) == nil)
            #expect(thumbnail(id: bad) == nil)
            #expect(thumbnail(kind: bad) == nil)
            #expect(thumbnail(variant: bad) == nil)
        }
        #expect(thumbnail(original: sha.uppercased()) == nil)
        #expect(thumbnail(digest: String(sha.dropLast())) == nil)
        #expect(thumbnail(digest: String(repeating: "g", count: 64)) == nil)
        #expect(thumbnail(bytes: 0) == nil)
        #expect(thumbnail(bytes: 8 * 1024 * 1024 + 1) == nil)
        #expect(thumbnail(width: .max, height: .max) == nil)
        #expect(thumbnail(width: 4096, height: 4096) == nil)
        #expect(thumbnail(height: -1) == nil)
        #expect(thumbnail(scale: 0) == nil)
        #expect(thumbnail(scale: 5) == nil)
        #expect(thumbnail(expiry: Date(timeIntervalSinceReferenceDate: .infinity)) == nil)
    }
}
