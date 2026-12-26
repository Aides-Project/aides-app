import SwiftUI

/// Decorative artwork. Supply ordered, interchangeable renditions from a single
/// adapter and put the accessible name on the enclosing control or caption.
/// If size is nil the caller must provide a bounded frame (e.g. a banner).
struct ArtworkView<Fallback: View>: View {
    let references: [ImageReference]
    let source: any ImageSource
    var size: CGSize? = nil
    var priority: TaskPriority = .userInitiated
    var mode: ContentMode = .fit
    var alignment: Alignment = .center
    var template = false
    var interpolation: Image.Interpolation? = .high
    var retryID: UUID? = nil
    var pipeline = ImagePipeline.shared
    @ViewBuilder let fallback: () -> Fallback

    private struct Request: Equatable {
        let source: ObjectIdentifier
        let candidates: [ImageReference]
        let retryID: UUID?
    }

    private struct Frame {
        let reference: ImageReference
        let image: CGImage
    }

    @ViewState private var loaded: Frame?
    @ViewState private var failed: Request?
    @ViewState private var expiredThrough = Date.distantPast

    var body: some View {
        let candidates = references.filter {
            ($0.expiresAt ?? .distantFuture) > expiredThrough && source.permits($0)
        }
        let request = Request(source: ObjectIdentifier(source), candidates: candidates, retryID: retryID)
        let frame = current(candidates)
        let expiry = candidates.compactMap(\.expiresAt).min()

        Color.clear
            .frame(width: size?.width, height: size?.height)
            .overlay(alignment: alignment) {
                if let frame {
                    let image = Image(decorative: frame.image, scale: CGFloat(frame.reference.scale))
                        .renderingMode(template ? .template : .original).resizable()
                    (interpolation.map { image.interpolation($0) } ?? image).aspectRatio(contentMode: mode)
                } else if candidates.isEmpty || failed == request {
                    fallback()
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .transaction { $0.animation = nil }
            .task(id: request, priority: priority) {
                if let loaded, !candidates.contains(loaded.reference) { self.loaded = nil }
                failed = nil
                guard !candidates.isEmpty else { return }
                await resolve(request, preview: frame)
            }
            .task(id: expiry) {
                guard let expiry else { return }
                while expiry > Date() {
                    do { try await Task.sleep(for: .seconds(max(0, min(86_400, expiry.timeIntervalSinceNow)))) }
                    catch { return }
                }
                if !Task.isCancelled { expiredThrough = expiry }
            }
    }

    // This must run inside body. Starting even an immediately satisfied task
    // is too late for the first frame when a row or window is recreated.
    private func current(_ candidates: [ImageReference]) -> Frame? {
        for candidate in candidates {
            if loaded?.reference == candidate { return loaded }
            if let image = pipeline.peek(candidate, from: source) {
                return Frame(reference: candidate, image: image)
            }
        }
        return nil
    }

    private func resolve(_ request: Request, preview: Frame?) async {
        var candidates = request.candidates[...]
        while let first = candidates.first {
            // PNG and its WebP derivative satisfy the same pixel request. Check
            // both local representations before asking the source to transfer one.
            let group = candidates.prefix(2).prefix {
                $0.original == first.original && $0.scale == first.scale && $0.variant == first.variant &&
                    ($0 == first || $0.format != first.format)
            }
            if let preview, group.contains(preview.reference), source.permits(preview.reference) {
                if loaded?.reference != preview.reference { loaded = preview }
                return
            }
            for localOnly in group.count > 1 ? [true, false] : [false] {
                for candidate in group {
                    guard !Task.isCancelled else { return }
                    guard let image = await pipeline.load(candidate, from: source,
                        priority: priority, localOnly: localOnly) else { continue }
                    guard !Task.isCancelled, source.permits(candidate) else { return }
                    loaded = Frame(reference: candidate, image: image)
                    return
                }
            }
            candidates = candidates.dropFirst(group.count)
        }
        if !Task.isCancelled { failed = request }
    }
}
