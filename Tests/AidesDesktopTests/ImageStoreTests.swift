import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import AidesDesktop

@MainActor private final class LocalCover: ImageSource {
    let url: URL?
    var checks = 0
    var allowedChecks = Int.max

    init(_ url: URL? = nil) { self.url = url }

    func allows(_ reference: ImageReference) -> Bool {
        checks += 1
        return checks <= allowedChecks
    }

    nonisolated func bundledImage(for reference: ImageReference) -> URL? { url }
    nonisolated func decode(_ data: Data, for reference: ImageReference) -> CGImage? { nil }
}

@MainActor struct ImageStoreTests {
    private let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    private var cache: URL { root.appending(component: "cache") }
    private var bundle: URL { root.appending(component: "bundle") }
    private var store: ImageStore { ImageStore(directory: cache, bundleRoot: bundle) }
    private let data = Data([1, 2, 3])

    private func setup() throws {
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    }

    private func reference(_ policy: ImagePolicy = .publicCache, kind: String = "cover",
                           expires: Date? = nil) -> ImageReference {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return ImageReference(source: "fixture", scope: UUID(), resource: "local", kind: kind,
                              original: digest, digest: digest, format: .png, bytes: data.count,
                              width: 1, height: 1, scale: 1, policy: policy, expiresAt: expires)!
    }

    @Test func reopenAndRevalidate() async throws {
        try setup()
        defer { try? FileManager.default.removeItem(at: root) }
        let ref = reference(), source = LocalCover()
        await store.save(data, for: ref, source: source)
        let file = cache.appending(component: ref.cacheKey)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(await store.disk(reference(), source: source) == data)
        #expect(await store.disk(reference(kind: "different"), source: source) == nil)
        #expect(await store.disk(reference(expires: .distantPast), source: source) == nil)
        source.allowedChecks = 0
        #expect(await store.disk(ref, source: source) == nil)
        source.allowedChecks = Int.max
        try Data([9, 8, 7]).write(to: file)
        #expect(await store.disk(ref, source: source) == nil)
        try Data(repeating: 1, count: 4096).write(to: file)
        #expect(await store.disk(ref, source: source) == nil)
        await store.save(data, for: ref, source: source)
        #expect(await store.disk(ref, source: source) == data)
    }

    @Test func memoryOnlyAndReadOnlyNeverPersist() async throws {
        try setup()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = bundle.appending(component: "cover")
        try data.write(to: file)
        let source = LocalCover(file)
        for policy in [ImagePolicy.memoryOnly, .bundleOnly] {
            let ref = reference(policy)
            await store.save(data, for: ref, source: source)
            #expect(await store.disk(ref, source: source) == nil)
        }
        #expect(await store.bundled(reference(.memoryOnly), source: source) == nil)
        #expect(source.checks == 0)
        #expect(await store.bundled(reference(.bundleOnly), source: source) == data)
        #expect(await store.bundled(reference(), source: source) == data)
        source.allowedChecks = source.checks + 1
        #expect(await store.bundled(reference(), source: source) == nil)
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }

    @Test func expiryRevocationAndCancellationCannotCommit() async throws {
        try setup()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = LocalCover(), ref = reference()
        await store.save(data, for: reference(expires: .distantPast), source: source)
        await store.save(Data([3, 2, 1]), for: ref, source: source)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await store.save(data, for: ref, source: source)
        }
        await cancelled.value
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        source.allowedChecks = source.checks + 1
        await store.save(data, for: ref, source: source)
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).isEmpty)
    }

    @Test func rejectsLinksAndOutsideFiles() async throws {
        try setup()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appending(component: "bundle-extra")
        let file = outside.appending(component: "cover")
        let ref = reference()
        let fm = FileManager.default
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        try data.write(to: file)
        let leaf = bundle.appending(component: "leaf")
        let parent = bundle.appending(component: "parent")
        try fm.createSymbolicLink(at: leaf, withDestinationURL: file)
        try fm.createSymbolicLink(at: parent, withDestinationURL: outside)
        for url in [file, leaf, parent.appending(component: "cover"), bundle.appending(path: "../bundle-extra/cover")] {
            #expect(await store.bundled(ref, source: LocalCover(url)) == nil)
        }
        try fm.createSymbolicLink(at: cache, withDestinationURL: outside)
        await store.save(data, for: ref, source: LocalCover())
        #expect(try fm.contentsOfDirectory(atPath: outside.path) == ["cover"])
        try fm.removeItem(at: cache)
        try fm.createDirectory(at: cache, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let diskFile = cache.appending(component: ref.cacheKey)
        try fm.createSymbolicLink(at: diskFile, withDestinationURL: file)
        #expect(await store.disk(ref, source: LocalCover()) == nil)
        try fm.removeItem(at: diskFile)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try fm.linkItem(at: file, to: diskFile)
        #expect(await store.disk(ref, source: LocalCover()) == nil)
        await store.save(data, for: ref, source: LocalCover())
        #expect(try Data(contentsOf: file) == data)
        #expect(await store.disk(ref, source: LocalCover()) == data)
    }

    @Test func trimsAbandonedWritesButLeavesOtherFilesAlone() async throws {
        try setup()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: cache, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let abandoned = cache.appending(component: ".pending-" + UUID().uuidString)
        let inFlight = cache.appending(component: ".pending-" + UUID().uuidString)
        let unrelated = cache.appending(component: "other")
        for file in [abandoned, inFlight, unrelated] { try data.write(to: file) }
        for file in [abandoned, unrelated] {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        }
        let ref = reference()
        await store.save(data, for: ref, source: LocalCover())
        let names = try fm.contentsOfDirectory(atPath: cache.path)
        #expect(Set(names) == [ref.cacheKey, "other", inFlight.lastPathComponent])
    }

    @Test func respectsBudgetAndTouchesLastUse() async throws {
        try setup()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = LocalCover(), a = reference(), b = reference(kind: "b"), c = reference(kind: "c")
        let limited = ImageStore(directory: cache, byteLimit: 2 * data.count)
        await limited.save(data, for: a, source: source)
        await limited.save(data, for: b, source: source)
        let fm = FileManager.default
        for (offset, ref) in [a, b].enumerated() {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(offset + 1))],
                                 ofItemAtPath: cache.appending(component: ref.cacheKey).path)
        }
        #expect(await limited.disk(a, source: source) == data)
        await limited.save(data, for: c, source: source)
        #expect(await limited.disk(b, source: source) == nil)
        #expect(await limited.disk(a, source: source) == data)
        #expect(await limited.disk(c, source: source) == data)
        await ImageStore(directory: cache, byteLimit: 1).save(data, for: b, source: source)
        #expect(try Set(fm.contentsOfDirectory(atPath: cache.path)) == [a.cacheKey, c.cacheKey])
        try fm.removeItem(at: cache)
        try data.write(to: cache)
        await limited.save(data, for: a, source: source)
        #expect(await limited.disk(a, source: source) == nil)
        #expect(try Data(contentsOf: cache) == data)
    }
}
