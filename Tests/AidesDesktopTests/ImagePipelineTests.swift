import CryptoKit
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import AidesDesktop

private actor StorageProbe: ImageStorage {
    var operations = [String]()
    let diskBytes: Data?
    let bundledBytes: Data?

    init(disk: Data? = nil, bundled: Data? = nil) {
        diskBytes = disk
        bundledBytes = bundled
    }

    func disk(_ reference: ImageReference, source: any ImageSource) async -> Data? {
        operations.append("disk")
        return diskBytes
    }

    func bundled(_ reference: ImageReference, source: any ImageSource) async -> Data? {
        operations.append("bundle")
        return bundledBytes
    }

    func save(_ data: Data, for reference: ImageReference, source: any ImageSource) async {
        operations.append("save")
    }
}

/// An unrelated thumbnail source. Deliberately keeps cancelled transports alive
/// until released, as can happen when a response is already on the wire.
@MainActor
private final class ThumbnailSource: ImageSource {
    static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAEgAAABICAYAAABV7bNHAAAAK0lEQVR4nO3BAQ0AAADCoPdPbQ43oAAAAAAAAAAAAAAAAAAAPgxRSAABHLYB8AAAAABJRU5ErkJggg==")!
    static let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
    let scope = UUID()
    let decodes = Mutex(0)
    var allowed = Set<ImageReference>()
    var checks = 0
    var fetched = [ImageReference]()
    var response: Data? = png
    var hold = false
    var held = [CheckedContinuation<Void, Never>]()
    var cancellations = 0
    var active = 0
    var peak = 0

    func reference(_ policy: ImagePolicy = .memoryOnly, resource: String = "thumbnail",
                   expiresAt: Date? = nil, width: Int = 72, height: Int = 72) -> ImageReference {
        let reference = ImageReference(source: "gallery", scope: scope, resource: resource, kind: "thumbnail",
                                       original: Self.digest, digest: Self.digest, format: .png, bytes: Self.png.count,
                                       width: width, height: height, scale: 1, policy: policy, expiresAt: expiresAt)!
        allowed.insert(reference)
        return reference
    }

    func allows(_ reference: ImageReference) -> Bool {
        checks += 1
        return allowed.contains(reference)
    }

    func fetch(_ reference: ImageReference) async -> Data? {
        fetched.append(reference)
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        if hold { await withCheckedContinuation { held.append($0) } }
        if Task.isCancelled { cancellations += 1 }
        return response
    }

    nonisolated func decode(_ data: Data, for reference: ImageReference) -> CGImage? {
        #expect(!Thread.isMainThread)
        decodes.withLock { $0 += 1 }
        if reference.height == 4096 {
            // A narrow bitmap with padded rows to distinguish pixel cost from file size.
            return CGContext(data: nil, width: 1, height: 4096, bitsPerComponent: 8, bytesPerRow: 4096,
                             space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(4))
        }
        try #require(condition())
    }

    func release() {
        hold = false
        for task in held { task.resume() }
        held.removeAll()
    }
}

@MainActor struct ImagePipelineTests {
    @Test func memoryOnlyIsScopedAndRevocableWithNoFileAccess() async throws {
        let storage = StorageProbe(disk: ThumbnailSource.png, bundled: ThumbnailSource.png)
        let pipeline = ImagePipeline(store: storage)
        let a = ThumbnailSource(), b = ThumbnailSource()
        let first = a.reference(), second = b.reference()
        #if DEBUG
        pipeline.onEvent = { _, _ in Issue.record("Private thumbnails must never trigger diagnostics") }
        #endif
        let image = try #require(await pipeline.load(first, from: a))
        #expect(pipeline.peek(first, from: a) === image)
        #expect(await pipeline.load(first, from: a) === image)
        #expect(a.decodes.withLock { $0 } == 1)
        #expect(pipeline.peek(first, from: b) == nil)
        #expect(pipeline.peek(second, from: b) == nil)
        #expect(await pipeline.load(second, from: b) != nil)
        pipeline.invalidate(scope: a.scope)
        #expect(pipeline.peek(first, from: a) == nil)
        #expect(pipeline.peek(second, from: b) != nil)
        b.allowed.removeAll()
        #expect(pipeline.peek(second, from: b) == nil)
        #expect(await pipeline.load(second, from: b) == nil)
        #expect(a.fetched == [first] && b.fetched == [second])
        #expect(await storage.operations.isEmpty)
    }

    @Test func publicPixelsCanBeReusedOnlyWithFreshPermission() async throws {
        let storage = StorageProbe(disk: ThumbnailSource.png)
        let pipeline = ImagePipeline(store: storage)
        let a = ThumbnailSource(), b = ThumbnailSource()
        let first = a.reference(.publicCache)
        #if DEBUG
        var events = [String]()
        pipeline.onEvent = { event, _ in events.append(event) }
        #endif
        let image = try #require(await pipeline.load(first, from: a))
        pipeline.invalidate(scope: a.scope)
        #expect(await pipeline.load(first, from: b) == nil)
        let second = b.reference(.publicCache)
        #expect(pipeline.peek(second, from: b) === image)
        #expect(pipeline.peek(b.reference(.publicCache, expiresAt: .distantPast), from: b) == nil)
        #expect(await storage.operations == ["disk"])
        #if DEBUG
        #expect(events == ["disk", "decode", "peek"])
        #endif
        #expect(a.fetched.isEmpty && b.fetched.isEmpty)
    }

    @Test func localPrewarmAndBundleOnlyNeverFetch() async {
        let storage = StorageProbe(disk: Data([0]), bundled: ThumbnailSource.png)
        let pipeline = ImagePipeline(store: storage)
        let source = ThumbnailSource()
        #expect(await pipeline.load(source.reference(.publicCache), from: source, localOnly: true) != nil)
        #expect(await pipeline.load(source.reference(.bundleOnly), from: source) != nil)
        #expect(await storage.operations == ["disk", "bundle", "bundle"])
        let empty = ImagePipeline(store: StorageProbe())
        #expect(await empty.load(source.reference(.publicCache), from: source, localOnly: true) == nil)
        #expect(await empty.load(source.reference(.bundleOnly), from: source) == nil)
        #expect(source.fetched.isEmpty)
    }

    @Test func onlyVerifiedNetworkPixelsReachDiskAndSurviveRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = ThumbnailSource()
        let reference = source.reference(.publicCache)
        let pipeline = ImagePipeline(store: ImageStore(directory: root))
        source.response = Data(repeating: 0, count: reference.bytes)
        #expect(await pipeline.load(reference, from: source) == nil)
        #expect(source.decodes.withLock { $0 } == 0)
        source.response = ThumbnailSource.png
        #expect(await pipeline.load(source.reference(.publicCache, width: 73), from: source) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(await pipeline.load(reference, from: source) != nil)
        let restarted = ImagePipeline(store: ImageStore(directory: root))
        source.response = nil
        #expect(await restarted.load(reference, from: source) != nil)
        #expect(source.fetched.count == 3)
    }

    @Test func expiryAndRevocationRejectLateResponses() async throws {
        for expires in [true, false] {
            let source = ThumbnailSource()
            source.hold = true
            let storage = StorageProbe()
            let pipeline = ImagePipeline(store: storage)
            let reference = source.reference(.publicCache, expiresAt: expires ? Date(timeIntervalSinceNow: 0.3) : nil)
            let task = Task { await pipeline.load(reference, from: source) }
            try await source.waitFor { source.active == 1 }
            if expires { try await source.waitFor { !reference.isCurrent } }
            else { source.allowed.removeAll() }
            source.release()
            #expect(await task.value == nil)
            #expect(pipeline.peek(source.reference(.publicCache), from: source) == nil)
            #expect(await storage.operations == ["disk", "bundle"])
            #expect(source.decodes.withLock { $0 } == 0)
        }
    }

    @Test func identicalPublicBytesDoNotMergeInFlightAcrossScopes() async throws {
        let storage = StorageProbe()
        let pipeline = ImagePipeline(store: storage)
        let a = ThumbnailSource(), b = ThumbnailSource()
        let first = a.reference(.publicCache), second = b.reference(.publicCache)
        a.hold = true
        b.hold = true
        defer { a.release(); b.release() }
        let left = Task { await pipeline.load(first, from: a) }
        let right = Task { await pipeline.load(second, from: b) }
        try await a.waitFor { a.active == 1 && b.active == 1 }
        a.allowed.removeAll()
        pipeline.invalidate(scope: a.scope)
        #expect(await left.value == nil)
        a.release()
        b.release()
        #expect(await right.value != nil)
        try await a.waitFor { a.active == 0 }
        #expect(a.cancellations == 1 && b.cancellations == 0)
        #expect(pipeline.peek(first, from: a) == nil)
        #expect(pipeline.peek(second, from: b) != nil)
        #expect(await storage.operations.filter { $0 == "save" }.count == 1)
    }

    @Test func onlyLastConsumerCancelsAndDecodeIsShared() async throws {
        let pipeline = ImagePipeline(store: StorageProbe())
        let source = ThumbnailSource()
        source.hold = true
        let reference = source.reference()
        let first = Task { await pipeline.load(reference, from: source) }
        try await source.waitFor { source.active == 1 }
        let checks = source.checks
        let second = Task { await pipeline.load(reference, from: source) }
        try await source.waitFor { source.checks > checks }
        first.cancel()
        #expect(await first.value == nil)
        #expect(await pipeline.load(reference, from: source, localOnly: true) == nil)
        source.release()
        #expect(await second.value != nil)
        #expect(source.fetched == [reference])
        #expect(source.cancellations == 0)
        #expect(source.decodes.withLock { $0 } == 1)

        pipeline.clearMemory()
        source.hold = true
        let last = Task { await pipeline.load(reference, from: source) }
        try await source.waitFor { source.active == 1 }
        last.cancel()
        #expect(await last.value == nil)
        let retry = Task { await pipeline.load(reference, from: source) }
        source.release()
        #expect(await retry.value != nil)
        #expect(source.cancellations == 1 && source.peak == 1)
    }

    @Test func cancelledTransportsKeepSlotsWhileLocalPrewarmContinues() async throws {
        let storage = StorageProbe(bundled: ThumbnailSource.png)
        let pipeline = ImagePipeline(store: storage)
        let source = ThumbnailSource()
        source.hold = true
        let tasks = (0..<16).map { index in
            let reference = source.reference(resource: "item-\(index)")
            return Task { await pipeline.load(reference, from: source) }
        }
        try await source.waitFor { source.active == 4 }
        for task in tasks { task.cancel() }
        pipeline.invalidate(scope: source.scope)
        for task in tasks { #expect(await task.value == nil) }
        let next = Task { await pipeline.load(source.reference(resource: "next"), from: source) }
        #expect(await pipeline.load(source.reference(.bundleOnly), from: source, localOnly: true) != nil)
        #expect(source.fetched.count == 4)
        source.release()
        #expect(await next.value != nil)
        #expect(source.cancellations == 4 && source.peak == 4 && source.fetched.count == 5)
    }

    @Test func memoryLimitsUseRecencyAndDecodedStride() async throws {
        let pipeline = ImagePipeline(store: StorageProbe())
        let source = ThumbnailSource()
        let small = (0..<129).map { source.reference(resource: "item-\($0)") }
        for item in small.prefix(128) { try #require(await pipeline.load(item, from: source) != nil) }
        #expect(pipeline.peek(small[0], from: source) != nil)
        #expect(await pipeline.load(small[128], from: source) != nil)
        #expect(pipeline.peek(small[1], from: source) == nil)
        #expect(pipeline.peek(small[0], from: source) != nil)
        let a = source.reference(resource: "a", width: 1, height: 4096)
        let b = source.reference(resource: "b", width: 1, height: 4096)
        #expect(await pipeline.load(a, from: source)?.bytesPerRow == 4096)
        #expect(await pipeline.load(b, from: source)?.bytesPerRow == 4096)
        #expect(pipeline.peek(a, from: source) == nil)
        #expect(pipeline.peek(b, from: source) != nil)
        pipeline.clearMemory()
        #expect(pipeline.peek(b, from: source) == nil)
    }
}
