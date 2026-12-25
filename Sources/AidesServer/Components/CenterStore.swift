import AidesCore
import Foundation

/// A per-workspace, memory-only cache. The signed catalog has its own durable
/// store. Neither stale website copy nor a cache hit can satisfy an install.
actor CenterStore {
    typealias Fetch = @Sendable (URL, Int) async throws -> ServiceResponse

    private struct Resource: Hashable {
        let path: String
        let limit: Int
        let hash: String?
        let width: Int?
        let height: Int?

        init(locale: String) {
            path = CenterDocuments.base + locale + "/index.json"
            limit = CenterDocuments.indexLimit
            hash = nil
            width = nil
            height = nil
        }

        // Only a previously projected descriptor can reach this initializer.
        init(_ item: CJ) throws {
            path = try item.field("path")
            hash = try item.field("sha256")
            guard let bytes = item["bytes"]?.intValue else { throw CenterDocuments.failure }
            limit = bytes
            width = item["width"]?.intValue
            height = item["height"]?.intValue
        }

        func load(_ fetch: Fetch) async throws -> Data {
            try Task.checkCancellation()
            let endpoint = try ServiceEndpoint(official: "https://aides.dev/component-center/v1")
            let url = try endpoint.validate("https://aides.dev" + path)
            let reply = try await fetch(url, limit)
            try Task.checkCancellation()
            let mime = reply.headers["content-type"]?.components(separatedBy:";").first?
                .trimmingCharacters(in:.whitespaces).lowercased()
            let data = reply.body
            guard reply.status == 200, mime == (width == nil ? "application/json" : "image/png"),
                  !data.isEmpty, data.count <= limit else { throw CenterDocuments.failure }
            if let hash {
                guard data.count == limit, LocalImport.digest(data) == hash else { throw CenterDocuments.failure }
            }
            if let width, let height {
                _ = try CenterArtwork.checkPNG(data, width:width, height:height)
            }
            return data
        }
    }

    private struct File {
        let data: Data
        let time: Date
    }

    private struct Flight {
        let id = UUID()
        var waiters: [UUID:CheckedContinuation<File,any Error>]
        var task: Task<Void,Never>?
    }

    private struct Snapshot {
        let stamp: OfficialCatalog.Stamp
        let digest: String
        let content: CJ
        let time: Date
    }

    private let fetch: Fetch
    private let budget: Int
    private let now: @Sendable () -> Date
    private var verified: (OfficialCatalog.Stamp, Date)?
    private var indexes = [String:Snapshot]()
    private var cache = [Resource:File]()
    private var recent = [Resource]()
    private var used = 0
    private var active = 0
    private var queue = [Resource]()
    private var flights = [Resource:Flight]()

    init(budget: Int = 24 * 1024 * 1024, now: @escaping @Sendable () -> Date = { Date() },
         fetch: @escaping Fetch = { url, limit in
             let endpoint = try ServiceEndpoint(official:"https://aides.dev/component-center/v1")
             return try await ServiceTransport().send(endpoint, url:url, method:"GET", limit:limit, timeout:12)
         }) {
        self.budget = budget
        self.now = now
        self.fetch = fetch
    }

    func record(_ stamp: OfficialCatalog.Stamp) {
        if let verified, stamp.revision < verified.0.revision { return }
        verified = (stamp, now())
    }

    func checkedAt(_ stamp: OfficialCatalog.Stamp) -> Date? {
        verified?.0 == stamp ? verified?.1 : nil
    }

    struct Reply {
        let content: CJ
        let cached: Bool
        let time: Date
    }

    func index(locale: String, catalog: OfficialCatalog) async throws -> Reply {
        guard ["en","zh"].contains(locale) else { throw CenterDocuments.failure }
        let prior = indexes[locale].flatMap { $0.stamp == catalog.stamp ? $0 : nil }
        if let prior, (0..<300).contains(now().timeIntervalSince(prior.time)) {
            return Reply(content:prior.content, cached:true, time:prior.time)
        }
        do {
            let file = try await download(Resource(locale:locale))
            try Task.checkCancellation()
            let digest = LocalImport.digest(file.data)
            let content: CJ
            if let prior, prior.digest == digest {
                content = prior.content
            } else {
                let json = try CenterDocuments.decode(file.data, locale:locale)
                content = try CenterDocuments.index(json, signed:catalog.entries)
            }
            if indexes[locale]?.stamp.revision ?? 0 <= catalog.stamp.revision {
                indexes[locale] = Snapshot(stamp:catalog.stamp, digest:digest, content:content, time:file.time)
            }
            return Reply(content:content, cached:false, time:file.time)
        } catch {
            try Task.checkCancellation()
            guard let prior else { throw CenterDocuments.failure }
            return Reply(content:prior.content, cached:true, time:prior.time)
        }
    }

    func resource(_ request: CJ, locale: String, stamp: OfficialCatalog.Stamp) async throws -> Reply {
        guard let index = indexes[locale], index.stamp == stamp,
              let id = request["component"]?.stringValue, PackageContract.validID(id),
              let entry = index.content["entries"]?.list.first(where: { $0["id"] == .string(id) })
        else { throw CenterDocuments.failure }
        let pointer: CJ?
        if request["kind"] == .string("detail") {
            pointer = entry["detail"]
        } else {
            guard let name = request["asset"]?.stringValue, CenterDocuments.artwork[name] != nil,
                  let scale = request["scale"]?.intValue, (1...2).contains(scale) else { throw CenterDocuments.failure }
            pointer = entry["assets"]?[name]?.list.first { $0["scale"] == .int(scale) }
        }
        guard let pointer, pointer["sha256"] == request["sha256"] else { throw CenterDocuments.failure }
        let key = try Resource(pointer)
        let file: File
        let cached: Bool
        if let hit = cache[key] {
            recent.removeAll { $0 == key }
            recent.append(key)
            file = hit
            cached = true
        } else {
            file = try await download(key)
            cached = false
        }
        try Task.checkCancellation()
        guard indexes[locale]?.digest == index.digest else { throw CenterDocuments.failure }
        let content: CJ
        if key.width != nil {
            content = .string(file.data.base64EncodedString())
        } else {
            let json = try CenterDocuments.decode(file.data, locale:locale)
            content = try CenterDocuments.detail(json, entry:entry)
        }
        return Reply(content:content, cached:cached, time:file.time)
    }

    private func download(_ key: Resource) async throws -> File {
        let subscriber = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if var existing = flights[key], existing.waiters.count < 32 {
                    existing.waiters[subscriber] = continuation
                    flights[key] = existing
                } else if flights[key] == nil, flights.count < 64 {
                    flights[key] = Flight(waiters:[subscriber:continuation])
                    queue.append(key)
                    pump()
                } else {
                    continuation.resume(throwing:CenterDocuments.failure)
                }
            }
        } onCancel: {
            Task { await self.cancel(key, subscriber) }
        }
    }

    private func pump() {
        while active < 4, !queue.isEmpty {
            let key = queue.removeFirst()
            guard let id = flights[key]?.id else { continue }
            active += 1
            flights[key]?.task = Task {
                do {
                    let data = try await key.load(fetch)
                    finish(key, id, .success(File(data:data, time:now())))
                } catch {
                    finish(key, id, .failure(CenterDocuments.failure))
                }
            }
        }
    }

    private func cancel(_ key: Resource, _ subscriber: UUID) {
        guard let waiter = flights[key]?.waiters.removeValue(forKey:subscriber) else { return }
        waiter.resume(throwing:CancellationError())
        if flights[key]?.waiters.isEmpty == true {
            queue.removeAll { $0 == key }
            flights.removeValue(forKey:key)?.task?.cancel()
        }
    }

    private func finish(_ key: Resource, _ id: UUID, _ result: Result<File,any Error>) {
        active -= 1
        defer { pump() }
        guard let flight = flights[key], flight.id == id else { return }
        flights[key] = nil
        if case .success(let file) = result, key.hash != nil, file.data.count <= budget {
            while used + file.data.count > budget || recent.count >= 256 {
                used -= cache.removeValue(forKey:recent.removeFirst())?.data.count ?? 0
            }
            cache[key] = file
            recent.append(key)
            used += file.data.count
        }
        for waiter in flight.waiters.values { waiter.resume(with:result) }
    }
}
