import AidesCore
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// The detail receipt grants one foreground attempt. No page input, cached
/// favorite, URL or model result can create a preview from a search hit.
struct MetPreviewDetail: Equatable, Sendable {
    let objectID, revision, title, citation: String

    init?(_ result: ComponentJSON) {
        guard result.text("source") == "met", result.text("status") == "ok",
              result.items("items").count == 1, let row = result.items("items").first, row.flag("openImage"),
              let id = row["objectID"]?.stringValue, id.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil,
              row.text("objectURL") == "https://www.metmuseum.org/art/collection/search/" + id,
              let stamp = row["metadataDate"]?.stringValue, stamp.utf8.count <= 64, stamp.hasSuffix("Z"),
              (try? Date(stamp, strategy: .iso8601)) != nil ||
                (try? Date(stamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) != nil,
              let citation = row["citation"]?.stringValue, (1...2048).contains(citation.utf8.count),
              row.text("title").utf8.count <= 512 else { return nil }
        objectID = id
        revision = stamp
        self.citation = citation
        title = row.text("title")
    }

    struct Delivery: Sendable {
        let reference: ImageReference
        let deadline: ContinuousClock.Instant
        let bytes: Data
    }

    @concurrent
    func verify(_ reply: ComponentJSON, scope: UUID, started: ContinuousClock.Instant) async -> Delivery? {
        guard !Task.isCancelled, reply.objectValue?.count == 10, reply.text("status") == "ok",
              reply.text("objectID") == objectID, reply.text("revision") == revision,
              reply.text("citation").utf8.elementsEqual(citation.utf8),
              reply.text("mediaType") == "image/png", let ttl = reply["milliseconds"]?.intValue,
              (1...60_000).contains(ttl), let width = reply["width"]?.intValue, (1...640).contains(width),
              let height = reply["height"]?.intValue, (1...640).contains(height),
              let base64 = reply["png"]?.stringValue, base64.utf8.count <= 2_796_204,
              let data = Data(base64Encoded: base64), data.count <= 2 << 20,
              data.base64EncodedString() == base64 else { return nil }
        let deadline = started.advanced(by: .milliseconds(ttl))
        let digest = reply.text("digest")
        let remaining = ContinuousClock.now.duration(to: deadline)
        let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
        guard seconds > 0, let ref = ImageReference(
            source: "met", scope: scope, resource: objectID, kind: "preview", original: digest, digest: digest,
            format: .png, bytes: data.count, width: width, height: height, scale: 1, policy: .memoryOnly,
            expiresAt: Date.now.addingTimeInterval(seconds)
        ), ref.matches(data), Self.png(data, matches: ref) != nil, !Task.isCancelled, deadline > .now else { return nil }
        return Delivery(reference: ref, deadline: deadline, bytes: data)
    }

    static func png(_ data: Data, matches reference: ImageReference) -> CGImageSource? {
        guard data.starts(with: [137,80,78,71,13,10,26,10]),
              data.suffix(12).elementsEqual([0,0,0,0,73,69,78,68,174,66,96,130]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              properties[kCGImagePropertyPixelWidth as String] as? Int == reference.width,
              properties[kCGImagePropertyPixelHeight as String] as? Int == reference.height else { return nil }
        return source
    }
}

/// One approved detail owns one private scope. The signed-in host supplies the
/// descriptor and bytes together, so the adapter consumes its payload once.
/// Even a new approval for this same object must re-check rights on the host.
@MainActor @Observable
final class MetPreview: ImageSource {
    enum Phase { case ready, loading, showing, ended }
    let detail: MetPreviewDetail
    let scope = UUID()
    private(set) var phase: Phase = .ready
    private(set) var reference: ImageReference?
    private var deadline: ContinuousClock.Instant?
    @ObservationIgnored private var bytes: Data?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    private let pipeline: ImagePipeline
    let active: @MainActor () -> Bool
    private let request: @MainActor () async throws -> ComponentJSON

    init(detail: MetPreviewDetail, pipeline: ImagePipeline = .shared, active: @escaping @MainActor () -> Bool,
         request: @escaping @MainActor () async throws -> ComponentJSON) {
        self.detail = detail
        self.pipeline = pipeline
        self.active = active
        self.request = request
    }

    var image: CGImage? {
        guard phase == .showing, let reference else { return nil }
        return pipeline.peek(reference, from: self)
    }

    func allows(_ reference: ImageReference) -> Bool {
        guard phase != .ended, reference == self.reference, let deadline, deadline > .now else { return false }
        return active()
    }

    func fetch(_ reference: ImageReference) async -> Data? {
        guard permits(reference) else { return nil }
        defer { bytes = nil }
        return bytes
    }

    nonisolated func decode(_ data: Data, for reference: ImageReference) -> CGImage? {
        guard let source = MetPreviewDetail.png(data, matches: reference),
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return image
    }

    func load() async {
        guard phase == .ready else { return }
        phase = .loading
        defer { if phase != .showing { end() } }
        guard !Task.isCancelled, active() else { return }
        let started = ContinuousClock.now
        guard let reply = try? await request(), !Task.isCancelled, phase == .loading, active(),
              let delivery = await detail.verify(reply, scope: scope, started: started),
              !Task.isCancelled, phase == .loading, active() else { return }
        deadline = delivery.deadline
        reference = delivery.reference
        bytes = delivery.bytes
        let until = delivery.deadline
        expiry = Task { [weak self, pipeline, scope] in
            do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
            guard let self else { pipeline.invalidate(scope: scope); return }
            self.end()
        }
        guard await pipeline.load(delivery.reference, from: self) != nil, !Task.isCancelled,
              permits(delivery.reference) else { return }
        phase = .showing
    }

    func end() {
        guard phase != .ended else { return }
        phase = .ended
        expiry?.cancel()
        expiry = nil
        reference = nil
        deadline = nil
        bytes = nil
        pipeline.invalidate(scope: scope)
    }
}
