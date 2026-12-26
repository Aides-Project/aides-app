import CoreGraphics
import Foundation

protocol ImageStorage: Sendable {
    func disk(_ reference: ImageReference, source: any ImageSource) async -> Data?
    func bundled(_ reference: ImageReference, source: any ImageSource) async -> Data?
    func save(_ data: Data, for reference: ImageReference, source: any ImageSource) async
}

extension ImageStore: ImageStorage {}

/// The main actor owns authorization, consumers and decoded pixels only.
/// Disk I/O, byte verification and rendering preparation run off the main actor.
@MainActor
final class ImagePipeline {
    static let shared = ImagePipeline()

    private enum Phase: CaseIterable { case local, network }

    private final class Request {
        var phase = Phase.local
        var localOnly = Set<UUID>()
        let reference: ImageReference
        let source: any ImageSource
        var priority: TaskPriority
        var consumers = [UUID: CheckedContinuation<CGImage?, Never>]()
        var task: Task<Void, Never>?

        init(_ reference: ImageReference, from source: any ImageSource, priority: TaskPriority) {
            self.reference = reference
            self.source = source
            self.priority = priority
        }

        func resume(with image: CGImage?) {
            for consumer in consumers.values { consumer.resume(returning: image) }
            consumers.removeAll()
        }
    }

    private struct Entry {
        let key: String
        let privateScope: UUID?
        let image: CGImage
        let cost: Int
    }

    #if DEBUG
    /// Test instrumentation for authorized public artwork only.
    var onEvent: ((String, ImageReference) -> Void)?
    #endif

    private func record(_ event: String, _ reference: ImageReference) {
        #if DEBUG
        if reference.policy == .publicCache { onEvent?(event, reference) }
        #endif
    }

    private let store: any ImageStorage
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private var memory = [Entry]()
    private var requests = [ImageReference: Request]()
    private var queue = [Request]()
    private var active = [ImageReference: Phase]()

    init(store: any ImageStorage = ImageStore()) {
        self.store = store
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.clearMemory() }
        }
        pressure.activate()
    }

    func clearMemory() {
        memory.removeAll()
    }

    func peek(_ reference: ImageReference, from source: any ImageSource) -> CGImage? {
        guard source.permits(reference) else { return nil }
        return cached(reference)
    }

    private func cached(_ reference: ImageReference) -> CGImage? {
        guard let index = memory.firstIndex(where: { $0.key == reference.cacheKey }) else { return nil }
        let entry = memory.remove(at: index)
        memory.append(entry)
        record("peek", reference)
        return entry.image
    }

    private func remember(_ image: CGImage, for reference: ImageReference) {
        let limit = 24 * 1024 * 1024
        guard image.bytesPerRow > 0, image.bytesPerRow <= limit / image.height else { return }
        let cost = image.bytesPerRow * image.height
        let scope = reference.policy == .memoryOnly ? reference.scope : nil
        memory.removeAll { $0.key == reference.cacheKey }
        var total = memory.reduce(cost) { $0 + $1.cost }
        while memory.count >= 128 || total > limit { total -= memory.removeFirst().cost }
        memory.append(Entry(key: reference.cacheKey, privateScope: scope, image: image, cost: cost))
    }

    func load(_ reference: ImageReference, from source: any ImageSource,
              priority: TaskPriority = .userInitiated, localOnly: Bool = false) async -> CGImage? {
        guard !Task.isCancelled, source.permits(reference) else { return nil }
        if let image = cached(reference) { return image }

        // A local prewarm must never wait for an in-flight download.
        if localOnly, requests[reference]?.phase == .network || active[reference] == .network { return nil }
        let id = UUID()
        let result: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let request = requests[reference] ?? Request(reference, from: source, priority: priority)
                request.consumers[id] = continuation
                if localOnly { request.localOnly.insert(id) }
                request.priority = max(request.priority, priority)
                if requests[reference] == nil {
                    requests[reference] = request
                    queue.append(request)
                    start()
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard let request = self.requests[reference],
                      let consumer = request.consumers.removeValue(forKey: id) else { return }
                request.localOnly.remove(id)
                consumer.resume(returning: nil)
                if request.consumers.isEmpty { self.cancel(reference) }
            }
        }
        guard !Task.isCancelled, source.permits(reference) else { return nil }
        return result
    }

    func invalidate(scope: UUID) {
        for reference in requests.keys where reference.scope == scope { cancel(reference) }
        // Only verified public and bundled pixels may outlive the current scope.
        memory.removeAll { $0.privateScope == scope }
    }

    private func cancel(_ reference: ImageReference) {
        guard let request = requests.removeValue(forKey: reference) else { return }
        request.task?.cancel()
        request.resume(with: nil)
        queue.removeAll { $0 === request }
        // The active slot stays occupied until the underlying work really exits.
    }

    private func start() {
        // Network latency must not hold up local prewarming. Both queues are
        // independently bounded, including tasks still draining after cancellation.
        for phase in Phase.allCases {
            while active.values.count(where: { $0 == phase }) < 4 {
                let available = queue.indices.filter {
                    queue[$0].phase == phase && active[queue[$0].reference] == nil
                }
                guard let index = available.max(by: { queue[$0].priority < queue[$1].priority }) else { break }
                let request = queue.remove(at: index)
                let reference = request.reference
                active[reference] = phase
                request.task = Task(priority: request.priority) {
                    defer {
                        active[reference] = nil
                        start()
                    }
                    await run(reference, request: request)
                }
            }
        }
    }

    private func run(_ reference: ImageReference, request: Request) async {
        let source = request.source
        let image = request.phase == .local
            ? await local(reference, from: source)
            : await download(reference, from: source)
        guard requests[reference] === request else { return }
        if !Task.isCancelled, source.permits(reference) {
            if let image {
                remember(image, for: reference)
                requests[reference] = nil
                request.resume(with: image)
                return
            }
            if request.phase == .local, reference.policy != .bundleOnly {
                for id in request.localOnly {
                    request.consumers.removeValue(forKey: id)?.resume(returning: nil)
                }
                request.localOnly.removeAll()
                if !request.consumers.isEmpty {
                    request.phase = .network
                    queue.append(request)
                    return
                }
            }
        }
        requests[reference] = nil
        request.resume(with: nil)
    }

    private func local(_ reference: ImageReference, from source: any ImageSource) async -> CGImage? {
        guard !Task.isCancelled, source.permits(reference) else { return nil }
        // Another authorized request might have populated memory while queued.
        if let image = cached(reference) { return image }
        if reference.policy == .publicCache,
           let data = await store.disk(reference, source: source), !Task.isCancelled, source.permits(reference),
           let image = await Self.decode(data, for: reference, from: source),
           !Task.isCancelled, source.permits(reference) {
            record("disk", reference)
            record("decode", reference)
            return image
        }

        guard reference.policy != .memoryOnly, !Task.isCancelled, source.permits(reference),
              let data = await store.bundled(reference, source: source),
              !Task.isCancelled, source.permits(reference),
              let image = await Self.decode(data, for: reference, from: source),
              !Task.isCancelled, source.permits(reference) else { return nil }
        record("bundle", reference)
        record("decode", reference)
        return image
    }

    private func download(_ reference: ImageReference, from source: any ImageSource) async -> CGImage? {
        guard !Task.isCancelled, source.permits(reference) else { return nil }
        if let image = cached(reference) { return image }
        guard let data = await source.fetch(reference), !Task.isCancelled, source.permits(reference) else { return nil }
        record("network", reference)
        let decoded = await Self.decode(data, for: reference, from: source)
        guard !Task.isCancelled, source.permits(reference) else { return nil }
        guard let image = decoded else {
            source.rejectedDownload(reference)
            return nil
        }
        record("decode", reference)
        if reference.policy == .publicCache {
            await store.save(data, for: reference, source: source)
        }
        return image
    }

    @concurrent
    private static func decode(_ data: Data, for reference: ImageReference, from source: any ImageSource) async -> CGImage? {
        guard !Task.isCancelled, reference.matches(data), !Task.isCancelled,
              let image = source.decode(data, for: reference),
              image.width == reference.width, image.height == reference.height else { return nil }
        return image
    }
}
